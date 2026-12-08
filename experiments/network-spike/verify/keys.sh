#!/bin/bash
# Makes each node's static ML-KEM-1024 and P-384 keys with the author's agent (built unchanged for
# linux/arm64 and installed as /usr/local/bin/agent), and "publishes" the public halves as
# /tmp/peers.json on every node (the stand-in for the control plane). Also peers n1-n3 on demand.
set -e
. "$(dirname "$0")/lib.sh"
echo -n "[" > "$STATE/peers.json"; sep=""
for i in 1 2 3; do
  pub=$(on $i "agent keygen -node n$i -wgpub \$(wg pubkey < /etc/wg.key) -addr \$(ip -4 -o addr show eth0 | awk '{print \$4}' | cut -d/ -f1)")
  echo -n "$sep$pub" >> "$STATE/peers.json"; sep=","
done
echo "]" >> "$STATE/peers.json"
for i in 1 2 3; do limactl copy "$STATE/peers.json" "${VMS[$((i-1))]}:/tmp/peers.json"; done
echo "published $(wc -c < "$STATE/peers.json") bytes"
addpeer() { local a=$1 b=$2; on $a "wg set wg0 peer $(wgpub $b) endpoint $(uip $b):51820 allowed-ips $P::$b/128,$P:1::${b}1/128,$P:1::${b}2/128"; }
addpeer 1 3; addpeer 3 1
