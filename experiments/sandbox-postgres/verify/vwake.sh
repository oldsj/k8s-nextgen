#!/bin/bash
# vwake.sh <mode> <id> <ns> <ip> <n> [restore flags] : the author's wake.sh, wrapped in a packet capture of client SYNs.
# Counts SYNs per client source port (a port with more than one SYN = a retransmitted SYN).
M=$1; shift; P=/work/logs/cap-$M.pcap
tcpdump -i any -nn -U -w $P 'tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn and (dst port 5432 or dst port 6432)' >/dev/null 2>&1 & TP=$!; sleep 1
DELAY=${DELAY:-0} bash /work/wake.sh $M "$@" | grep -v '^$'
sleep 0.5; kill $TP; wait $TP 2>/dev/null
tcpdump -nn -r $P 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i==">"){print $(i-1)" > "$(i+1)}}' | sort | uniq -c | awk '{split($4,d,"."); n[d[5]" "$1]++} END{for(k in n){split(k,a," "); printf "pcap: to port %s, %d connection(s) with %d SYN(s) each\n", a[1], n[k], a[2]}}'
rm -f $P
