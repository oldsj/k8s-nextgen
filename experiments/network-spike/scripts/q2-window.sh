#!/bin/bash
# Q2: the responder installs D seconds late, timed so WireGuard's own rekey (120 s after the last
# handshake) falls inside the window where the two sides hold different PSKs.
# Usage: q2-window.sh A B D     e.g. q2-window.sh n1 n2 5
. "$(dirname "$0")/lib.sh"
A=$1 B=$2 D=$3
a=$(num $A) b=$(num $B); SRC=$P:1::${a}1 DST=$P:1::${b}1; PUBB=$(cat $STATE/pub.$B)
bgrun $B keyx agent keyx serve -q
ex $A "agent keyx run -peer $B -q -kick readd >/dev/null; ping -c2 -W1 -I $SRC $DST >/dev/null"
bgrun $B keyx agent keyx serve -q -delay ${D}s
hs=$(ex $A "wg show wg0 latest-handshakes | grep $PUBB | cut -f2")
total=$((120 + D + 25))
bgrun $A cap "timeout $total tcpdump -ni eth0 -w /tmp/win.pcap udp port 51820"
bgrun $A ping "ping -D -i 0.01 -W1 -w $total -I $SRC $DST"
now=$(ex $A "date +%s"); wait_s=$((hs + 118 - now)); echo "handshake at $hs; exchange in $wait_s s (2 s before the rekey), responder installs $D s later"
sleep $wait_s
ex $A "date +%s; agent keyx run -peer $B -q | head -1"
sleep $((total - wait_s + 3))
ex $A "tail -2 /tmp/ping.log | head -1"
ex $A "tcpdump -tt -nr /tmp/win.pcap 2>/dev/null | awk '/length 148/{print \"init\", int(\$1)-$hs, \$3} /length 92/{print \"resp\", int(\$1)-$hs, \$3}' | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/x/' | tr '\n' ';'"; echo
ex $A "awk '{print \$1}' /tmp/ping.log | tr -d '[]' | awk -v hs=$hs 'NR>1 && \$1-p>0.3 {printf \"reply gap %.2fs ending at +%.1fs; \", \$1-p, \$1-hs} {p=\$1}'"; echo
