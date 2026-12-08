#!/bin/bash
# Q2(b): the preshared key is really used. Pair n1-n2.
. "$(dirname "$0")/lib.sh"
PUB2=$(cat $STATE/pub.n2); EP2=$(cat $STATE/ip.n2):51820; AIPS2="$P::2/128,$P:1::21/128,$P:1::22/128"
png() { ex n1 "ping -c 20 -i 0.05 -W1 -I $P:1::11 $P:1::21 | grep transmitted"; }
bgrun n2 keyx agent keyx serve -q; sleep 1
echo "1. matching keys from an exchange, n1 re-adds peer n2 to force a fresh handshake:"
ex n1 "agent keyx run -peer n2 -q -kick readd | head -1"; png
echo "   psk n1: $(ex n1 "wg show wg0 preshared-keys | grep $PUB2 | cut -c46-53")  n2: $(ex n2 "wg show wg0 preshared-keys | grep $(cat $STATE/pub.n1) | cut -c46-53")"
echo "2. n1 alone sets a different random PSK, no new handshake:"
ex n1 "wg genpsk > /tmp/bad.psk; wg set wg0 peer $PUB2 preshared-key /tmp/bad.psk"; png
echo "3. n1 re-adds peer n2 with that PSK (forces a handshake under the mismatched key):"
ex n1 "wg set wg0 peer $PUB2 remove; wg set wg0 peer $PUB2 preshared-key /tmp/bad.psk endpoint $EP2 allowed-ips $AIPS2"; png
ex n1 "wg show wg0 latest-handshakes | grep $PUB2"
echo "4. a new exchange with readd restores traffic:"
ex n1 "agent keyx run -peer n2 -q -kick readd | head -1"; png
