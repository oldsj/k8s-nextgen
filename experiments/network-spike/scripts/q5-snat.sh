#!/bin/bash
# Q5 (SNAT part): an instance's node-local IPv4 reaches the internet only through the node's masquerade,
# and only to declared destinations.
. "$(dirname "$0")/lib.sh"
A4=100.64.1.11
c() { ex n1 "curl -s -o /dev/null -w '%{http_code}' --max-time 5 --interface $A4 https://$1/ ; echo ' exit='\$?"; }
ex n1 "nft delete table ip nat 2>/dev/null; nft delete table ip out4 2>/dev/null; true"
echo "no masquerade, 1.1.1.1:443: $(c 1.1.1.1)"
ex n1 "nft add table ip nat; nft add chain ip nat post '{ type nat hook postrouting priority srcnat; }'; nft add rule ip nat post ip saddr 100.64.0.0/10 oif eth0 masquerade"
echo "masquerade, no egress filter, 9.9.9.9:443: $(c 9.9.9.9)"
ex n1 "nft add table ip out4; nft add set ip out4 declared '{ type ipv4_addr . inet_service; }'; nft add element ip out4 declared '{ 1.1.1.1 . 443 }'
  nft add chain ip out4 egress '{ type filter hook output priority 0; policy accept; }'
  nft add rule ip out4 egress ip saddr 100.64.0.0/10 ip daddr 100.64.0.0/10 accept
  nft add rule ip out4 egress ip saddr 100.64.0.0/10 ip daddr . tcp dport @declared accept
  nft add rule ip out4 egress ip saddr 100.64.0.0/10 counter reject with icmp admin-prohibited"
echo "masquerade + declared outbound, 1.1.1.1:443 (declared): $(c 1.1.1.1)"
echo "masquerade + declared outbound, 9.9.9.9:443 (undeclared): $(c 9.9.9.9)"
ex n1 "curl -s -o /dev/null --max-time 5 --interface $A4 https://9.9.9.9/ 2>&1; curl -sS -o /dev/null --max-time 5 --interface $A4 https://9.9.9.9/ 2>&1 | head -1"
ex n1 "nft delete table ip out4; nft delete table ip nat"
