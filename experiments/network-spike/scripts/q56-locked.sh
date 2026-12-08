#!/bin/bash
# Q5 relay throughput in one short hold, then Q6 in its own hold (deletes n1..n4 to stay in budget).
. "$(dirname "$0")/lib.sh"
A=$P:1::11 L=$P:1::21 A4=100.64.1.11
lock_take
bgrun n2 iperfs iperf3 -s -B $L -p 5201
bgrun n1 relay2 agent relay -listen 100.64.255.1:5201 -target "[$L]:5201" -map $A4=$A
sleep 1
echo "Q5 single stream 10 s, direct IPv6:"; ex n1 "iperf3 -6 -c $L -B $A -t 10 | grep -E 'sender|receiver'"
echo "Q5 single stream 10 s, IPv4 through the relay:"; ex n1 "iperf3 -4 -c 100.64.255.1 -B $A4 -p 5201 -t 10 | grep -E 'sender|receiver'"
ex n2 "grep 'Accepted connection' /tmp/iperfs.log | tail -1"
lock_drop
kc delete pod -l role=meshnode --wait=true
sh "$HERE/manifests/gen-bench.sh" | kc apply -f - 2>&1 | grep -v Warning
bash "$HERE/scripts/q6-bench.sh" 20 2   # takes its own hold
