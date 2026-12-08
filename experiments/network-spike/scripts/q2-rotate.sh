#!/bin/bash
# Q2(d): rotate the PSK every 60 s under ping -i 0.01 and iperf3 -b 50M, and count what is lost.
# Initiator options in $IOPTS (e.g. IOPTS="-kick ackreadd").
# Usage: q2-rotate.sh NAME INITIATOR RESPONDER SECONDS [responder keyx options...]
#   e.g. q2-rotate.sh prompt n1 n2 1200 ;  q2-rotate.sh late5s n3 n4 1200 -delay 5s
#        q2-rotate.sh never n1 n3 600 -noinstall ;  q2-rotate.sh kick n2 n4 600 -kick readd
. "$(dirname "$0")/lib.sh"
NAME=$1 A=$2 B=$3 SECS=$4; shift 4; ROPTS="$*"
a=$(num $A) b=$(num $B); SRC=$P:1::${a}1 DST=$P:1::${b}1
PUBB=$(cat $STATE/pub.$B)
out=$STATE/rot-$NAME.txt; : > $out
log() { echo "$*" | tee -a $out; }
bgrun $B keyx agent keyx serve
bgrun $B iperfs iperf3 -s -B $DST -1
sleep 1
log "scenario $NAME: initiator $A, responder $B ($ROPTS), $SECS s, rotation every 60 s"
# One exchange with a forced handshake first, so every run starts from matching keys in use.
ex $A "agent keyx run -peer $B -q -kick readd >/dev/null"
sleep 1
bgrun $B keyx agent keyx serve $ROPTS   # the scenario's responder behaviour starts after the matching start
ex $A "ping -c2 -W1 -I $SRC $DST >/dev/null"
ex $A "wg show wg0 latest-handshakes | grep $PUBB" | awk '{print "start handshake", $2}' | tee -a $out
bgrun $A hsmon "sh -c 'while true; do echo \$(date +%s) \$(wg show wg0 latest-handshakes | grep $PUBB | cut -f2); sleep 1; done'"
bgrun $A cap "timeout $((SECS+5)) tcpdump -ni eth0 -w /tmp/rot.pcap udp port 51820 and dst $(cat $STATE/ip.$B)"
bgrun $A ping "ping -D -i 0.01 -W1 -w $SECS -I $SRC $DST"
bgrun $A iperf "iperf3 -c $DST -B $SRC -b 50M -t $SECS -i 60"
ex $A "agent keyx run -peer $B -q -n $((SECS/60)) -every 60s $IOPTS" >> $out 2>&1 &
sleep $((SECS+8))
wait
ex $A "tail -2 /tmp/ping.log" | tee -a $out
ex $A "grep -o 'icmp_seq=[0-9]*' /tmp/ping.log | cut -d= -f2" > $STATE/seqs.$NAME
python3 - "$STATE/seqs.$NAME" <<'PY' | tee -a $out
import sys
s=sorted(set(int(x) for x in open(sys.argv[1]) if x.strip()))
gaps=[(b-a-1) for a,b in zip(s,s[1:]) if b-a>1]
print(f"ping: replies={len(s)} missing_inside_run={sum(gaps)} loss_events={len(gaps)} longest_missing_run={max(gaps) if gaps else 0} pings (x10 ms)")
PY
ex $A "grep -E 'sender|receiver' /tmp/iperf.log" | tee -a $out
ex $A "awk '{print \$2}' /tmp/hsmon.log | sort -u | grep -v '^0\$' | wc -l" | awk '{print "distinct successful handshakes seen:", $1}' | tee -a $out
ex $A "tcpdump -nr /tmp/rot.pcap 2>/dev/null | grep -c 'length 148'" | awk '{print "handshake initiations sent by initiator:", $1}' | tee -a $out
ex $A "awk '{print \$2}' /tmp/hsmon.log | uniq -c | awk '{print \$2}' | sed -n '2,\$p' | while read t; do echo \$t; done" > $STATE/hs.$NAME
ex $A "tcpdump -tt -nr /tmp/rot.pcap 2>/dev/null | grep 'length 148' | awk '{print int(\$1)}'" > $STATE/init.$NAME
log "handshake times (initiator's view): $(tr '\n' ' ' < $STATE/hs.$NAME)"
log "initiation times: $(tr '\n' ' ' < $STATE/init.$NAME)"
