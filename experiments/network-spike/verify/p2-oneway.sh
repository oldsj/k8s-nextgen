#!/bin/bash
# Part 1: the author's clean rotation procedure (-kick ackreadd) when traffic flows only from the
# responder towards the initiator (a client on the responder's node calling a server on the initiator's).
# Pings go from i21 (n2, responder) to i11 (n1, initiator); n1 sends only replies.
# Variant "nudge": right after each exchange the initiator sends one packet to the peer's node address,
# which starts the handshake at once.
# Usage: p2-oneway.sh plain|nudge
. "$(dirname "$0")/lib.sh"
MODE=$1
NUDGE=true; [ "$MODE" = nudge ] && NUDGE="ping -c1 -W1 $P::2 >/dev/null"
on 2 "pkill -f 'agent keyx serve'; sleep 0.2; nohup agent keyx serve -q -ack > /tmp/keyx.log 2>&1 &"; sleep 0.5
on 1 "agent keyx run -peer n2 -q -kick ackreadd >/dev/null; ping -c1 -W1 $P::2 >/dev/null"
on 2 "nohup ip netns exec i21 ping -D -i 0.01 -W1 -w 75 $P:1::11 > /tmp/oneway.log 2>&1 &"
sleep 5
for k in 1 2 3; do
  on 1 "date +%s.%N | sed 's/^/exchange at /'; agent keyx run -peer n2 -q -kick ackreadd > /dev/null; $NUDGE"
  sleep 20
done
sleep 12
on 2 "tail -2 /tmp/oneway.log | head -1; tr -d '[]' < /tmp/oneway.log | awk '/icmp_seq/ && p && \$1-p>0.3 {printf \"reply gap %.2f s ending at %.1f\n\", \$1-p, \$1} /icmp_seq/{p=\$1}'"
