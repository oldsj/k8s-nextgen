#!/bin/bash
# Part 1: PSK rotation every 60 s under ping -i 0.01 (instance to instance) and iperf3 -b 50M.
# Usage: p2-rotate.sh NAME A B SECS "RESPONDER OPTS" "INITIATOR OPTS"
#   clean:     p2-rotate.sh clean 1 2 360 "-ack" "-kick ackreadd"
#   never:     p2-rotate.sh never 2 3 300 "-noinstall" ""
#   natural:   p2-rotate.sh natural 3 1 360 "" ""
. "$(dirname "$0")/lib.sh"
NAME=$1 A=$2 B=$3 SECS=$4 ROPTS=$5 IOPTS=$6
SRC=$P:1::${A}1 DST=$P:1::${B}1 SRC2=$P:1::${A}2 DST2=$P:1::${B}2 PUBB=$(wgpub $B)
out=$STATE/rot-$NAME.txt; : > $out
log() { echo "$*" | tee -a $out; }
if [ -z "$POST_ONLY" ]; then
on $B "pkill -f 'agent keyx serve'; sleep 0.3; nohup agent keyx serve -q > /tmp/keyx.log 2>&1 &
  pkill -f 'iperf3 -s -B $DST2'; nohup ip netns exec i${B}2 iperf3 -s -B $DST2 -1 > /tmp/iperfs-$NAME.log 2>&1 &"
sleep 1
log "scenario $NAME: initiator n$A, responder n$B (responder: '$ROPTS'; initiator: '$IOPTS'), $SECS s, rotation every 60 s"
on $A "agent keyx run -peer n$B -q -kick readd >/dev/null"; sleep 1
on $B "pkill -f 'agent keyx serve'; sleep 0.3; nohup agent keyx serve $ROPTS > /tmp/keyx.log 2>&1 &"
on $A "ip netns exec i${A}1 ping -c2 -W1 $DST >/dev/null; wg show wg0 latest-handshakes | grep $PUBB" | awk '{print "start handshake", $2}' | tee -a $out
on $A "
nohup bash -c 'while true; do echo \$(date +%s) \$(wg show wg0 latest-handshakes | grep $PUBB | cut -f2); sleep 1; done' > /tmp/hs-$NAME.log 2>&1 & echo \$! > /tmp/hs-$NAME.pid
nohup timeout $((SECS+5)) tcpdump -ni eth0 -w /tmp/rot-$NAME.pcap udp port 51820 and dst $(uip $B) > /dev/null 2>&1 &
nohup ip netns exec i${A}1 ping -D -i 0.01 -W1 -w $SECS $DST > /tmp/ping-$NAME.log 2>&1 &
nohup ip netns exec i${A}2 iperf3 -c $DST2 -b 50M -t $SECS -i 60 > /tmp/iperf-$NAME.log 2>&1 &
"
fi
[ -z "$POST_ONLY" ] && on $A "agent keyx run -peer n$B -q -n $((SECS/60)) -every 60s $IOPTS" >> $out 2>&1
on $A "while pgrep -f 'ping -D -i 0.01 -W1 -w $SECS $DST' >/dev/null || pgrep -f 'iperf3 -c $DST2' >/dev/null; do sleep 1; done"
on $A "kill \$(cat /tmp/hs-$NAME.pid); tail -2 /tmp/ping-$NAME.log | head -1" | tee -a $out
on $A "grep -o 'icmp_seq=[0-9]*' /tmp/ping-$NAME.log | cut -d= -f2" > $STATE/seqs.$NAME
on $A "tr -d '[]' < /tmp/ping-$NAME.log | awk '/icmp_seq/{print \$1}'" > $STATE/ts.$NAME
python3 - "$STATE/seqs.$NAME" "$STATE/ts.$NAME" <<'PY' | tee -a $out
import sys
s=sorted(set(int(x) for x in open(sys.argv[1]) if x.strip()))
gaps=[(b-a-1) for a,b in zip(s,s[1:]) if b-a>1]
print(f"ping: replies={len(s)} missing_inside_run={sum(gaps)} loss_events={len(gaps)} longest_missing_run={max(gaps) if gaps else 0} pings (x10 ms)")
ts=[float(x) for x in open(sys.argv[2]) if x.strip()]
big=[(round(b-a,2), round(a-ts[0],1)) for a,b in zip(ts,ts[1:]) if b-a>0.1]
print("reply gaps over 100 ms (gap s, at s after start):", big[:20])
PY
on $A "grep -E 'sender|receiver|error' /tmp/iperf-$NAME.log" | tee -a $out
on $A "awk '{print \$2}' /tmp/hs-$NAME.log | grep -v '^0\$' | sort -u | wc -l" | awk '{print "distinct successful handshakes seen:", $1}' | tee -a $out
on $A "tcpdump -nr /tmp/rot-$NAME.pcap 2>/dev/null | grep -c 'length 148'" | awk '{print "handshake initiations sent:", $1}' | tee -a $out
t0=$(head -1 $STATE/seqs.$NAME >/dev/null; on $A "head -2 /tmp/ping-$NAME.log | tail -1 | tr -d '[]' | cut -d' ' -f1 | cut -d. -f1")
log "handshake times (s after ping start): $(on $A "awk '{print \$2}' /tmp/hs-$NAME.log | grep -v '^0\$' | sort -u" | awk -v t=$t0 '{printf "%d ", $1-t}')"
log "initiation times (s after ping start): $(on $A "tcpdump -tt -nr /tmp/rot-$NAME.pcap 2>/dev/null | grep 'length 148' | awk '{print int(\$1)}'" | awk -v t=$t0 '{printf "%d ", $1-t}')"
