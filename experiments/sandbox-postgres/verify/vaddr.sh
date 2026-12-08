#!/bin/bash
# vaddr.sh : netstack (--network=sandbox): restore into a namespace with a DIFFERENT address
NET=sandbox; source /work/_v/vlib.sh
setup n7 /work/vpg/n7 v7 27 1
I=/work/vimg/n7; rm -rf $I; mkdir -p $I; $R checkpoint --image-path=$I n7; echo "checkpoint rc=$?"; $R delete -force n7
net v8 28; bundle /work/vb/n8 /work/vpg/n7 v8
echo "v8 addr before create: $(ip -n v8 -br addr show ev8)"
restore n8 /work/vb/n8 $I; sleep 1
echo "v8 addr after restore: $(ip -n v8 -br addr show ev8)"
for h in 10.77.28.2 10.77.27.2; do echo "connect $h: $(psql -h $h -Atc 'select inet_server_addr()' 2>&1 | head -1)"; done
ip netns exec v8 ping -c1 -W1 10.77.28.1 >/dev/null 2>&1; echo "arp/neigh in v8: $(ip -n v8 neigh | head -2)"
stopc n8 KILL
