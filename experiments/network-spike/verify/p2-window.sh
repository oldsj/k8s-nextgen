#!/bin/bash
# Part 1: one side installs late. As the author's q2-window.sh: the exchange runs about 2 s before
# WireGuard's own rekey (120 s after the last handshake); the initiator installs at once, the
# responder D seconds later. KICK=readd makes the initiator force a handshake at once instead.
# Usage: p2-window.sh A B D      e.g. p2-window.sh 1 2 70 ;  KICK=readd p2-window.sh 1 2 5
. "$(dirname "$0")/lib.sh"
A=$1 B=$2 D=$3
DST=$P:1::${B}1 PUBB=$(wgpub $B)
on $B "pkill -f 'agent keyx serve'; sleep 0.3; nohup agent keyx serve -q > /tmp/keyx.log 2>&1 &"; sleep 0.5
on $A "agent keyx run -peer n$B -q -kick readd >/dev/null; ip netns exec i${A}1 ping -c2 -W1 $DST >/dev/null"
on $B "pkill -f 'agent keyx serve'; sleep 0.3; nohup agent keyx serve -q -delay ${D}s > /tmp/keyx.log 2>&1 &"
hs=$(on $A "wg show wg0 latest-handshakes | grep $PUBB | cut -f2")
if [ -n "$KICK" ]; then total=$((D + 30)); wait_s=5; else total=$((120 + D + 25)); fi
on $A "nohup timeout $total tcpdump -ni eth0 -w /tmp/win.pcap udp port 51820 > /dev/null 2>&1 &
       nohup ip netns exec i${A}1 ping -D -i 0.01 -W1 -w $total $DST > /tmp/wping.log 2>&1 &"
now=$(on $A "date +%s"); [ -z "$KICK" ] && wait_s=$((hs + 118 - now))
echo "responder late by $D s; kick='${KICK:-none}'; exchange $wait_s s after start (last handshake at +0, rekey due at +120)"
sleep $wait_s
on $A "echo exchange at +\$((\$(date +%s) - $hs)) s; agent keyx run -peer n$B -q ${KICK:+-kick $KICK} | head -1"
sleep $((total - wait_s + 3))
on $A "tail -2 /tmp/wping.log | head -1"
on $A "tcpdump -tt -nr /tmp/win.pcap 2>/dev/null | awk '/length 148/{printf \"init +%d; \", int(\$1)-$hs} /length 92/{printf \"resp +%d; \", int(\$1)-$hs}'"; echo
on $A "tr -d '[]' < /tmp/wping.log | awk -v hs=$hs '/icmp_seq/ && NR>2 && \$1-p>0.3 {printf \"reply gap %.2f s ending at +%.1f s; \", \$1-p, \$1-hs} /icmp_seq/{p=\$1}'"; echo
