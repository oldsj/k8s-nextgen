#!/bin/bash
# Q3: an instance address that follows a move. X = P:1::22 starts on n2. n1 and n3 send UDP probes
# to X every 1 ms. n4 plays the control plane and moves X between n2 and n4, pushing the route to
# every node that holds one. Phases: moves | delayed | tcp | stale
. "$(dirname "$0")/lib.sh"
X=$P:1::22
PHASE=${1:-moves}
setup() { # ctl delay for n3
  for n in n1 n2 n3 n4; do bgrun $n keyx agent keyx serve -q -ack; done
  for n in n1 n2 n4; do bgrun $n ctl agent ctl serve -name $n; done
  bgrun n3 ctl agent ctl serve -name n3 -delay ${1:-0s}
  sleep 1
}
reset_x() { # put X back on n2, routes on n1 n3 n4 to n2
  # The holder of X must know its callers: n2 is not a peer of n3 in the starting topology.
  ex n2 "agent ctl call -from n2 -to n3 -prefix $P peer $P::3/128 $P:1::31/128" >/dev/null
  ex n4 "agent ctl call -from n4 -x $X release" >/dev/null; ex n2 "agent ctl call -from n2 -x $X release" >/dev/null
  ex n2 "agent ctl call -from n2 -x $X claim"
  for n in n1 n3 n4; do ex n4 "agent ctl call -from $n -x $X -to n2 -prefix $P route" >/dev/null; done
}
move() { ex n4 "agent ctl move -x $X -from $1 -to $2 -routes $3 -prefix $P"; }
case $PHASE in
moves)
  setup 0s
  ex n1 "ip -6 addr del $X/128 dev inst0" 2>/dev/null; ex n2 "ip -6 addr del $X/128 dev inst0" 2>/dev/null
  reset_x
  # n4 must be able to answer n1's instance once X lives there: the control plane tells n4 about
  # its new caller. n1 itself learns about n4 only when the route arrives (new peer + exchange).
  ex n4 "agent ctl call -from n4 -to n1 -prefix $P peer $P::1/128 $P:1::11/128"
  ex n1 "wg set wg0 peer $(cat $STATE/pub.n4) remove" 2>/dev/null
  bgrun n1 probe agent probe -from $P:1::11 -to $X -d 60s
  bgrun n3 probe agent probe -from $P:1::31 -to $X -d 60s
  sleep 3
  for i in 1 2 3 4 5; do
    move n2 n4 n1,n3,n2; sleep 3
    move n4 n2 n1,n3,n4; sleep 3
  done
  sleep 30
  echo "== n1 probe"; ex n1 "cat /tmp/probe.log"
  echo "== n3 probe"; ex n3 "cat /tmp/probe.log"
  ;;
delayed)
  setup 2s
  reset_x
  ex n2 "nstat -n >/dev/null"; ex n3 "nstat -n >/dev/null"
  bgrun n3 cap6 "timeout 15 tcpdump -ni any -w /tmp/icmp.pcap icmp6"
  bgrun n2 cap6 "timeout 15 tcpdump -ni wg0 -w /tmp/stale.pcap dst $X"
  bgrun n1 probe agent probe -from $P:1::11 -to $X -d 12s
  bgrun n3 probe agent probe -from $P:1::31 -to $X -d 12s
  sleep 3; move n2 n4 n1,n3,n2; sleep 12
  echo "== n1 probe"; ex n1 "cat /tmp/probe.log"
  echo "== n3 probe (route update delayed 2 s)"; ex n3 "cat /tmp/probe.log"
  echo "== n2 (old holder) counters after the move:"; ex n2 "nstat | grep -iE 'Ip6In|Icmp6Out' "
  echo "== packets to X arriving on n2's wg0 after it released X:"; ex n2 "tcpdump -nr /tmp/stale.pcap 2>/dev/null | wc -l"
  echo "== ICMPv6 seen on n3 during the run:"; ex n3 "tcpdump -nr /tmp/icmp.pcap 2>/dev/null | grep -v -E 'neighbor|router' | head -5; tcpdump -nr /tmp/icmp.pcap 2>/dev/null | grep -v -E 'neighbor|router' | wc -l"
  ;;
tcp)
  setup 0s
  reset_x
  bgrun n1 tcp agent tcpclient -from $P:1::11 -to $X -d 20s
  bgrun n3 tcp agent tcpclient -from $P:1::31 -to $X -d 20s
  sleep 3; date +%T.%N; move n2 n4 n1,n3,n2; sleep 8
  echo "== n1 tcp"; ex n1 "cat /tmp/tcp.log"; echo "== n3 tcp"; ex n3 "cat /tmp/tcp.log"
  ;;
stale)
  setup 10s
  reset_x
  move n2 n4 n1,n3,n2 &
  sleep 1
  echo "n2 no longer holds X but re-adds it and sends from it to n3's instance while n3's update is pending:"
  ex n2 "ip -6 addr add $X/128 dev inst0 nodad; ping -c 5 -i 0.2 -W1 -I $X $P:1::31 | grep transmitted"
  wait; sleep 1
  echo "after n3 applied the move:"
  ex n3 "ip -s -s link show wg0 | awk '/RX errors:/{getline; print \"n3 wg0 frame errors before:\", \$3}'"
  ex n2 "ping -c 5 -i 0.2 -W1 -I $X $P:1::31 | grep transmitted; ip -6 addr del $X/128 dev inst0"
  ex n3 "ip -s -s link show wg0 | awk '/RX errors:/{getline; print \"n3 wg0 frame errors after:\", \$3}'"
  ;;
esac
