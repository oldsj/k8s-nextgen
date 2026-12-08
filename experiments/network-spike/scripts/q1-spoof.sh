#!/bin/bash
# Q1: the receiver-side source check. n1 borrows an address of an instance on n3 and pings an instance on n2.
. "$(dirname "$0")/lib.sh"
ctr() { ex n2 "ip -s -s link show wg0" | awk '/RX: +bytes/{getline; e=$3; p=$2} /RX errors:/{getline; f=$3} END{print "rx_packets="p" rx_errors="e" frame="f}'; }
echo "n1 peers: $(ex n1 'wg show wg0 allowed-ips' | awk '{print $2,$3,$4}' | tr '\n' ';')"
ex n1 "ip -6 addr add $P:1::31/128 dev inst0 nodad" 2>/dev/null
ex n2 "pkill tcpdump; (timeout 30 tcpdump -ni wg0 -w /tmp/q1.pcap ip6 >/dev/null 2>&1 &)"; sleep 2
echo "before: $(ctr)"
echo "spoofed run (src $P:1::31 owned by n3, sent from n1):"
ex n1 "ping -c 100 -i 0.01 -W1 -I $P:1::31 $P:1::21 | tail -2 | head -1"
echo "after spoofed: $(ctr)"
echo "control run (src $P:1::11, n1's own instance):"
ex n1 "ping -c 100 -i 0.01 -W1 -I $P:1::11 $P:1::21 | tail -2 | head -1"
echo "after control: $(ctr)"
sleep 1; ex n2 "pkill tcpdump; sleep 1; tcpdump -nr /tmp/q1.pcap 2>/dev/null | awk '{print \$3, \$4, \$5}' | sed 's/,//' | sort | uniq -c"
ex n1 "ip -6 addr del $P:1::31/128 dev inst0"
echo "route side: sending to an address in no peer's AllowedIPs ($P:1::99):"
ex n1 "ping -c1 -W1 -I $P:1::11 $P:1::99 2>&1 | head -2"
echo "cold peer add n1<->n4 (not peered before): time from wg set on both sides to first reply"
i1=$(cat $STATE/ip.n1); i4=$(cat $STATE/ip.n4); GW=$(ex n1 "ip route show default | awk '{print \$3}'")
for run in 1 2 3 4 5; do
  ex n1 "wg set wg0 peer $(cat $STATE/pub.n4) remove" ; ex n4 "wg set wg0 peer $(cat $STATE/pub.n1) remove"
  t0=$(python3 -c 'import time;print(time.time())')
  ex n4 "ip route replace $i1/32 via $GW dev eth0 mtu 1370; wg set wg0 peer $(cat $STATE/pub.n1) endpoint $i1:51820 allowed-ips $P::1/128,$P:1::11/128"
  out=$(ex n1 "ip route replace $i4/32 via $GW dev eth0 mtu 1370; wg set wg0 peer $(cat $STATE/pub.n4) endpoint $i4:51820 allowed-ips $P::4/128,$P:1::41/128;
     ping -c1 -W2 -I $P:1::11 $P:1::41 | grep -o 'time=.*'")
  echo "run $run: wg set(n1) to first reply: $out"
done
ex n1 "wg set wg0 peer $(cat $STATE/pub.n4) remove"; ex n4 "wg set wg0 peer $(cat $STATE/pub.n1) remove"
