#!/bin/bash
# mknet.sh <name> <n> : netns <name> with 10.77.<n>.2, outer end 10.77.<n>.1 in the current netns
set -eu
N=$1; I=$2
ip netns add $N
ip link add v$N type veth peer name e$N
ip link set e$N netns $N
ip addr add 10.77.$I.1/24 dev v$N; ip link set v$N up
ip -n $N addr add 10.77.$I.2/24 dev e$N; ip -n $N link set e$N up; ip -n $N link set lo up
