#!/bin/bash
# Part 2, point 1: an instance must not send from another instance's address on the same node.
# On n1, instance i11 takes i12's addresses (IPv6 and IPv4) and sends to n2's instance i21.
# Three runs: no guard, an nftables guard keyed on the input interface, a tc eBPF guard on each veth.
. "$(dirname "$0")/lib.sh"
SPOOF6=$P:1::12; SPOOF4=100.64.1.12
on 2 "nft flush ruleset; ip netns exec i21 pkill tcpdump; true"
attempt() { # sends 50 pings from i11 as i12 (v6) and 50 legit; counts what n2's i21 sees
  on 2 "pkill -x tcpdump; rm -f /tmp/sg.pcap; nohup ip netns exec i21 timeout 8 tcpdump -ni eth0 -w /tmp/sg.pcap icmp6 >/dev/null 2>&1 &"; sleep 1.5
  on 1 "ip netns exec i11 ip -6 addr add $SPOOF6/128 dev eth0 nodad; ip netns exec i11 ip addr add $SPOOF4/32 dev eth0
        ip netns exec i11 ping -q -c 50 -i 0.01 -W1 -I $SPOOF6 $P:1::21 >/dev/null 2>&1
        ip netns exec i11 ping -c 50 -i 0.01 -W1 -I $P:1::11 $P:1::21 | grep -o '[0-9]* received' | sed 's/^/  legit pings from i11 own address: /'
        nft add table inet obs; nft add chain inet obs in '{ type filter hook input priority 0; }'
        nft add rule inet obs in ip saddr $SPOOF4 icmp type echo-request counter
        ip netns exec i11 ping -q -c 20 -i 0.01 -W1 -I $SPOOF4 100.64.0.1 >/dev/null 2>&1
        echo \"  IPv4 spoofed pings (20) reaching n1's input: \$(nft list chain inet obs in | grep -o 'packets [0-9]*')\"
        nft delete table inet obs
        ip netns exec i11 ip -6 addr del $SPOOF6/128 dev eth0; ip netns exec i11 ip addr del $SPOOF4/32 dev eth0"
  sleep 6
  on 2 "echo \"  seen at n2's i21: spoofed requests \$(tcpdump -nr /tmp/sg.pcap 2>/dev/null | grep -c '$SPOOF6 > .*echo request')\""
}
cnt6() { on 2 "tcpdump -nr /tmp/sg.pcap 2>/dev/null | grep 'echo request' | awk '{print \$3}' | sort | uniq -c"; }
echo "== 1. no guard"; attempt; cnt6
echo "== 2. nftables guard (inet table, prerouting at raw priority, set of ifname . address)"
on 1 "nft -f - <<EOF
table inet guard {
  set id6 { type ifname . ipv6_addr; elements = { \"vi11\" . $P:1::11, \"vi12\" . $P:1::12 } }
  set id4 { type ifname . ipv4_addr; elements = { \"vi11\" . 100.64.1.11, \"vi12\" . 100.64.1.12 } }
  chain pre {
    type filter hook prerouting priority raw; policy accept;
    iifname != \"vi*\" accept
    ip6 saddr fe80::/10 icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept
    iifname . ip6 saddr @id6 accept
    iifname . ip saddr @id4 accept
    meta protocol arp accept
    counter drop
  }
}
EOF
nft list chain inet guard pre | grep -c drop"
attempt; cnt6
on 1 "nft list chain inet guard pre | grep counter"
on 1 "nft delete table inet guard"
echo "== 3. tc eBPF guard (clsact ingress on vi11 and vi12, map ifindex -> addresses)"
on 1 "
hex16() { python3 -c \"import ipaddress,sys;print(' '.join(f'{b:02x}' for b in ipaddress.ip_address(sys.argv[1]).packed))\" \$1; }
le32() { python3 -c \"import sys,struct;print(' '.join(f'{b:02x}' for b in struct.pack('<I',int(sys.argv[1]))))\" \$1; }
rm -f /sys/fs/bpf/tc/globals/ident /sys/fs/bpf/tc/globals/counts
for v in vi11 vi12; do tc qdisc replace dev \$v clsact; tc filter replace dev \$v ingress bpf da obj /tmp/srcguard.o sec tc; done
for x in 1 2; do
  idx=\$(cat /sys/class/net/vi1\$x/ifindex)
  bpftool map update pinned /sys/fs/bpf/tc/globals/ident key hex \$(le32 \$idx) value hex \$(hex16 $P:1::1\$x) \$(hex16 100.64.1.1\$x) any
done
bpftool map dump pinned /sys/fs/bpf/tc/globals/ident | grep -c key"
attempt; cnt6
on 1 "bpftool map dump pinned /sys/fs/bpf/tc/globals/counts | grep -A3 '\"key\": 1' | tr -d ' \n'; echo"
