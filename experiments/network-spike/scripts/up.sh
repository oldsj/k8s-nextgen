#!/bin/bash
# Brings up the four "nodes": wg0, the per-peer MTU routes, inst0 with two instances each, and the
# need-to-know peers. Usage: scripts/up.sh   (pods must exist: manifests/gen-nodes.sh n1 n2 n3 n4 | kubectl apply -f -)
set -e
. "$(dirname "$0")/lib.sh"
NODES="n1 n2 n3 n4"
EDGES="n1-n2 n1-n3 n2-n4 n3-n4"
for n in $NODES; do
  until ex $n 'test -f /tmp/ready' 2>/dev/null; do sleep 2; done
  echo "$(ip_of $n)" > "$STATE/ip.$n"
done
GW=$(ex n1 "ip route show default | awk '{print \$3}'")
for n in $NODES; do
  i=$(num $n)
  ex $n "ip link del wg0 2>/dev/null; ip link del inst0 2>/dev/null; nft flush ruleset; true
    umask 077; wg genkey > /tmp/wg.key; wg pubkey < /tmp/wg.key > /tmp/wg.pub
    ip link add wg0 type wireguard
    wg set wg0 private-key /tmp/wg.key listen-port 51820
    ip -6 addr add $P::$i/128 dev wg0
    ip link set wg0 mtu 1310 up
    ip -6 route add $P::/48 dev wg0
    ip link add inst0 type dummy; ip link set inst0 up
    ip -6 addr add $P:1::${i}1/128 dev inst0 nodad
    ip -6 addr add $P:1::${i}2/128 dev inst0 nodad
    ip addr add 100.64.$i.11/32 dev inst0
    ip addr add 100.64.$i.12/32 dev inst0"
  ex $n "cat /tmp/wg.pub" > "$STATE/pub.$n"
done
addpeer() { # addpeer from to
  local a=$1 b=$2 j=$(num $2)
  ex $a "ip route replace $(cat $STATE/ip.$b)/32 via $GW dev eth0 mtu 1370
    wg set wg0 peer $(cat $STATE/pub.$b) endpoint $(cat $STATE/ip.$b):51820 allowed-ips $P::$j/128,$P:1::${j}1/128,$P:1::${j}2/128"
}
for e in $EDGES; do a=${e%-*}; b=${e#*-}; addpeer $a $b; addpeer $b $a; done
echo "prefix $P/48"
for n in $NODES; do echo "== $n"; ex $n "wg show wg0 | grep -E 'peer|allowed'"; done
