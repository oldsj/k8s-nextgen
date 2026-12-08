#!/bin/bash
# Run inside mvm-node. Two "hosts in miniature" (netns hA, hB) on one "node network" bridge sw0.
# Guest is always 10.78.0.2 behind tap0 on br0 inside hA or hB.
set -e
ip link add sw0 type bridge 2>/dev/null || true
ip addr add 10.78.0.1/24 dev sw0 2>/dev/null || true
ip link set sw0 up
n=0
for h in hA hB; do
  n=$((n+1))
  ip netns add $h 2>/dev/null || true
  ip link add v$h type veth peer name in$h 2>/dev/null || true
  ip link set v$h master sw0 up
  ip link set in$h netns $h 2>/dev/null || true
  ip netns exec $h bash -c "
    ip link set lo up
    ip link add br0 type bridge 2>/dev/null || true
    ip link set in$h master br0 up
    ip tuntap add tap0 mode tap 2>/dev/null || true
    ip link set tap0 master br0 up
    ip addr add 10.78.0.1$n/24 dev br0 2>/dev/null || true
    ip link set br0 up"
done
ip -br addr; ip netns exec hA ip -br addr; ip netns exec hB ip -br addr
