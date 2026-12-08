#!/bin/bash
# Part 1, key exchange: sizes and time over a real underlay between two VMs, then proof that the
# preshared key is used (pair n1-n2), with the author's agent unchanged.
. "$(dirname "$0")/lib.sh"
PUB2=$(wgpub 2); EP2=$(uip 2):51820; AIPS2="$P::2/128,$P:1::21/128,$P:1::22/128"
png() { on 1 "ip netns exec i11 ping -c 20 -i 0.05 -W1 $P:1::21 | grep transmitted"; }
on 2 "pkill -x agent; sleep 0.2; for x in 1 2; do nohup ip netns exec i2\$x agent echo -addr $P:1::2\$x -port 9000 -name n2i\$x >/dev/null 2>&1 & done; nohup agent keyx serve -q > /tmp/keyx.log 2>&1 &"; sleep 1
echo "== 100 exchanges n1->n2, responder installs, initiator installs (no forced handshake)"
on 1 "agent keyx run -peer n2 -n 100 -q"
echo "== 100 exchanges, no install on the initiator"
on 1 "agent keyx run -peer n2 -n 100 -q -noinstall"
echo "== 100 exchanges with -pfs"
on 1 "agent keyx run -peer n2 -n 100 -q -pfs"
echo "== proof"
echo "1. exchange, initiator re-adds peer n2 to force a handshake:"
on 1 "agent keyx run -peer n2 -q -kick readd | head -1"; sleep 0.5; png
echo "   psk n1: $(on 1 "wg show wg0 preshared-keys | grep $PUB2 | cut -c46-53")  n2: $(on 2 "wg show wg0 preshared-keys | grep $(wgpub 1) | cut -c46-53")"
echo "2. n1 alone sets a random PSK, no new handshake:"
on 1 "wg genpsk > /tmp/bad.psk; wg set wg0 peer $PUB2 preshared-key /tmp/bad.psk"; png
echo "3. n1 re-adds peer n2 with that PSK:"
on 1 "wg set wg0 peer $PUB2 remove; wg set wg0 peer $PUB2 preshared-key /tmp/bad.psk endpoint $EP2 allowed-ips $AIPS2"; png
on 1 "wg show wg0 latest-handshakes | grep $PUB2"
echo "4. new exchange with readd:"
on 1 "agent keyx run -peer n2 -q -kick readd | head -1"; sleep 0.5; png
