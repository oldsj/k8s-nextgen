#!/bin/bash
# Part 2, point 7: a small underlay MTU between n1 and n2, set as a route MTU on each node for the
# other's underlay address (so the VMs' own control path keeps 1500). Questions: does the tunnel
# still carry 1280-byte inner IPv6 packets, what happens to bigger ones, and what must the agent detect?
. "$(dirname "$0")/lib.sh"
U1=$(uip 1) U2=$(uip 2)
under() { on 1 "ip route replace $U2/32 dev eth0 mtu $1"; on 2 "ip route replace $U1/32 dev eth0 mtu $1"; }
restore() { on 1 "ip route del $U2/32 dev eth0 2>/dev/null; ip link set wg0 mtu 1420; ip -6 route replace $P::/48 dev wg0; ip -6 route del $P:1::21/128 2>/dev/null; true"
            on 2 "ip route del $U1/32 dev eth0 2>/dev/null; ip link set wg0 mtu 1420; ip -6 route replace $P::/48 dev wg0; nft flush ruleset; true"; }
ping6() { # ping6 SIZE : one DF ping from i11 to i21 with SIZE bytes of payload (packet = SIZE + 48)
  on 1 "ip netns exec i11 ping -c 3 -i 0.2 -W1 -M do -s $1 $P:1::21 2>&1 | grep -E 'received|too big|mtu' | tail -1"; }
frags() { on 2 "timeout 4 tcpdump -ni eth0 -c 50 'udp port 51820 or (ip[6:2] & 0x3fff != 0)' 2>/dev/null | awk '/frag|flags \[\+\]/{f++} {n++} END{print n+0, \"outer packets seen,\", f+0, \"fragments\"}'" & }
restore
echo "== WireGuard outer packets: DF set? (n1 -> n2, a 1400-byte inner ping)"
on 2 "timeout 3 tcpdump -vni eth0 -c 1 'udp port 51820 and greater 1300' 2>/dev/null | head -1 | grep -o 'flags \[[^]]*\]'" & sleep 0.5
on 1 "ip netns exec i11 ping -c 2 -W1 -s 1352 $P:1::21 >/dev/null"; wait
echo "== underlay 1340 (route MTU), wg0 1420 (too big for the path by 80 bytes)"
under 1340
frags; sleep 0.3; echo "1280-byte inner: $(ping6 1232)"; echo "1420-byte inner: $(ping6 1372)"; wait
echo "  TCP through it (iperf3 3 s): $(on 2 "nohup ip netns exec i21 iperf3 -s -1 -B $P:1::21 >/dev/null 2>&1 &"; sleep 0.5; on 1 "ip netns exec i11 iperf3 -c $P:1::21 -t 3 -f m | grep sender | awk '{print \$7, \$8, \"retr\", \$9}'")"
echo "== same, but the path drops IPv4 fragments (as some NATs and firewalls do)"
on 2 "nft add table ip f; nft add chain ip f in '{ type filter hook prerouting priority -400; }'; nft add rule ip f in ip frag-off '&' 0x3fff != 0 counter drop"
echo "1280-byte inner: $(ping6 1232)"; echo "1420-byte inner: $(ping6 1372)"
echo "  TCP (iperf3 3 s, 5 s timeout): $(on 2 "nohup ip netns exec i21 iperf3 -s -1 -B $P:1::21 >/dev/null 2>&1 &"; sleep 0.5; on 1 "timeout 8 ip netns exec i11 iperf3 -c $P:1::21 -t 3 --connect-timeout 3000 -f m 2>&1 | grep -E 'sender|error' | awk '{print \$0}' | cut -c1-90"; on 2 "pkill -f 'iperf3 -s -1'; true")"
on 2 "nft list chain ip f in | grep -o 'packets [0-9]*' | sed 's/^/  fragments dropped: /'"
echo "== the agent's fix: wg0 MTU = path MTU - 60 = 1280, or a per-peer route MTU on the instance routes"
on 1 "ip link set wg0 mtu 1280"
echo "wg0 1280: 1280-byte inner: $(ping6 1232); 1281-byte inner: $(ping6 1233)"
on 1 "ip link set wg0 mtu 1420; ip -6 route add $P:1::21/128 dev wg0 mtu 1280"
echo "wg0 1420 + route $P:1::21/128 mtu 1280 on n1: 1280-byte: $(ping6 1232); 1420-byte: $(ping6 1372)"
on 1 "ip netns exec i11 ip -6 route get $P:1::21 | grep -o 'mtu [0-9]*' | sed 's/^/  the instance learned PMTU: /'"
echo "  TCP after PMTU learned: $(on 2 "nohup ip netns exec i21 iperf3 -s -1 -B $P:1::21 >/dev/null 2>&1 &"; sleep 0.5; on 1 "timeout 8 ip netns exec i11 iperf3 -c $P:1::21 -t 3 -f m 2>&1 | grep -E 'sender|error' | cut -c1-90")"
echo "== underlay 1320: wg0 can be at most 1260, under IPv6's 1280 minimum"
under 1320; on 1 "ip -6 route del $P:1::21/128; ip link set wg0 mtu 1260; echo \"wg0 1260: IPv6 routes on wg0: \$(ip -6 route show dev wg0 | wc -l); ip -6 route add $P::/48 dev wg0 -> \$(ip -6 route add $P::/48 dev wg0 2>&1 || true)\"; ip link set wg0 mtu 1420; ip -6 route replace $P::/48 dev wg0"
echo "wg0 1420 over 1320 path, fragments passing: 1280-byte inner: $(on 2 'nft flush ruleset'; ping6 1232)"
restore
echo "restored: $(ping6 1372)"
