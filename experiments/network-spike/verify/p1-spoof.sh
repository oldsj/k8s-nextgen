#!/bin/bash
# Part 1: WireGuard's cryptokey routing as the receiver-side source check, on real nodes.
# An instance on n1 (namespace i11) takes the address of an instance placed elsewhere and pings
# n2's instance i21 through n1's forwarding path and the mesh. Counters are n2's wg0 RX counters.
. "$(dirname "$0")/lib.sh"
ctr() { on 2 "ip -s -s link show wg0" | awk '/RX: +bytes/{getline; p=$2; e=$3} /RX errors:/{getline; f=$3} END{print "rx_packets="p" rx_errors="e" frame="f}'; }
run() { # run LABEL SRC  (SRC is added to i11's eth0 for the run)
  local label=$1 src=$2
  [ "$src" != "$P:1::11" ] && on 1 "ip netns exec i11 ip -6 addr add $src/128 dev eth0 nodad"
  local b=$(ctr)
  local r=$(on 1 "ip netns exec i11 ping -c 100 -i 0.01 -W1 -I $src $P:1::21 | grep transmitted")
  sleep 1; local a=$(ctr)
  [ "$src" != "$P:1::11" ] && on 1 "ip netns exec i11 ip -6 addr del $src/128 dev eth0"
  echo "$label | $r | before: $b | after: $a"
}
on 2 "pkill tcpdump; (timeout 60 tcpdump -ni wg0 -w /tmp/p1.pcap ip6 >/dev/null 2>&1 &)"; sleep 2
run "spoof: address of an instance on n3 (n2 peers n3)" $P:1::31
run "spoof: address of n2's own other instance" $P:1::22
run "spoof: address in no peer's AllowedIPs" $P:1::99
run "control: i11's own address" $P:1::11
sleep 1; on 2 "pkill tcpdump; sleep 1; tcpdump -nr /tmp/p1.pcap 2>/dev/null | awk '{print \$3}' | sed 's/,//' | sort | uniq -c"
# A rooted node: n1 itself (not an instance) puts n3's instance address on its own dummy link.
on 1 "ip -6 addr add $P:1::31/128 dev node0 nodad"
b=$(ctr); r=$(on 1 "ping -c 50 -i 0.01 -W1 -I $P:1::31 $P:1::21 | grep transmitted"); sleep 1
echo "rooted node n1 sends as n3's instance | $r | before: $b | after: $(ctr)"
on 1 "ip -6 addr del $P:1::31/128 dev node0"
