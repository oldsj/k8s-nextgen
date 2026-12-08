#!/bin/bash
# Q5: IPv4 at the edges, on n1. SNAT for an instance's node-local IPv4; an IPv4 alias for a declared dependency.
. "$(dirname "$0")/lib.sh"
A=$P:1::11 L=$P:1::21 A4=100.64.1.11
echo "== SNAT"
ex n1 "nft delete table ip nat 2>/dev/null; nft delete table ip out4 2>/dev/null; true"
echo "without masquerade: $(ex n1 "curl -s -o /dev/null -w '%{http_code}' --max-time 5 --interface $A4 https://1.1.1.1/ ; echo ' exit='\$?")"
exi n1 "nft -f - <<N
table ip nat { chain post { type nat hook postrouting priority srcnat; ip saddr 100.64.0.0/10 oif eth0 masquerade; } }
table ip out4 {
  set declared { type ipv4_addr . inet_service; elements = { 1.1.1.1 . 443 } }
  chain egress { type filter hook output priority 0; policy accept;
    ip saddr 100.64.0.0/10 ip daddr 100.64.0.0/10 accept
    ip saddr 100.64.0.0/10 ip daddr . tcp dport @declared accept
    ip saddr 100.64.0.0/10 counter reject with icmp admin-prohibited }
}
N"
echo "with masquerade, declared 1.1.1.1:443: $(ex n1 "curl -s -o /dev/null -w '%{http_code}' --max-time 5 --interface $A4 https://1.1.1.1/ ; echo ' exit='\$?")"
echo "with masquerade, undeclared 9.9.9.9:443: $(ex n1 "curl -s -o /dev/null -w '%{http_code}' --max-time 5 --interface $A4 https://9.9.9.9/ 2>&1; echo ' exit='\$?")"
echo "== NAT46 in nftables (dnat an IPv4 packet to an IPv6 address)"
ex n1 "nft add table ip t46; nft add chain ip t46 out '{ type nat hook output priority -100; }'; nft add rule ip t46 out ip daddr 100.64.255.1 dnat ip6 to $L 2>&1; nft add rule ip t46 out ip daddr 100.64.255.1 dnat to $L 2>&1; nft delete table ip t46" 2>&1 | head -6
echo "== relay on the alias 100.64.255.1"
ex n1 "ip addr add 100.64.255.1/32 dev inst0 2>/dev/null; true"
bgrun n2 ledger agent echo -addr $L -port 5432 -name ledger
bgrun n2 iperfs iperf3 -s -B $L -p 5201
bgrun n1 relay agent relay -listen 100.64.255.1:5432 -target "[$L]:5432" -map $A4=$A
bgrun n1 relay2 agent relay -listen 100.64.255.1:5201 -target "[$L]:5201" -map $A4=$A
sleep 1
echo "IPv4-only client through the alias: $(ex n1 "echo hello | socat -t1 - TCP4:100.64.255.1:5432,bind=$A4")"
echo "ledger's view of the caller: $(ex n2 "ss -tn state established '( sport = :5432 )'" | tail -n +2 | awk '{print $4}' | head -1) (held connection below)"
ex n1 "(agent tcpclient -from $A4 -to 100.64.255.1 -port 5432 -d 3s -i 1s >/dev/null 2>&1 &) ; sleep 1"; ex n2 "ss -tn state established '( sport = :5432 )' | tail -n +2 | awk '{print \"  peer seen by ledger:\", \$4}'"
sleep 3
echo "round trips, 5 s, no pause: direct IPv6 vs through the alias"
ex n1 "agent tcpclient -from $A -to $L -port 5432 -d 5s -i 0"
ex n1 "agent tcpclient -from $A4 -to 100.64.255.1 -port 5432 -d 5s -i 0"
echo "single-stream throughput, 10 s (bench lock): direct IPv6 vs IPv4 through the relay"
lock_take
ex n1 "iperf3 -6 -c $L -B $A -t 10 | grep -E 'sender|receiver'"
ex n1 "iperf3 -4 -c 100.64.255.1 -B $A4 -t 10 | grep -E 'sender|receiver'"
lock_drop
ex n2 "grep -m2 'Accepted connection' /tmp/iperfs.log | tail -1" | sed 's/^/iperf3 server on L: /'
