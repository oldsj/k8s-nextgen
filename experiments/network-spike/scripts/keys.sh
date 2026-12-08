#!/bin/bash
# Builds the agent, copies it into every node, makes each node's static ML-KEM-1024 and P-384 keys,
# and "publishes" the public halves: a ConfigMap net-pubkeys (the control plane's record) and
# /tmp/peers.json in every pod.
set -e
. "$(dirname "$0")/lib.sh"
NODES=${NODES:-"n1 n2 n3 n4"}
(cd "$HERE/agent" && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o "$STATE/agent" .)
echo -n "[" > "$STATE/peers.json"; sep=""
for n in $NODES; do
  kc cp "$STATE/agent" "net-$n:/usr/local/bin/agent" >/dev/null
  ex $n "chmod +x /usr/local/bin/agent"
  pub=$(ex $n "agent keygen -node $n -wgpub \$(cat /tmp/wg.pub) -addr \$(ip -4 -o addr show eth0 | awk '{print \$4}' | cut -d/ -f1)")
  echo -n "$sep$pub" >> "$STATE/peers.json"; sep=","
done
echo "]" >> "$STATE/peers.json"
kc delete configmap net-pubkeys --ignore-not-found >/dev/null
kc create configmap net-pubkeys --from-file=peers.json="$STATE/peers.json" >/dev/null
kc label configmap net-pubkeys track=network >/dev/null
for n in $NODES; do kc cp "$STATE/peers.json" "net-$n:/tmp/peers.json" >/dev/null; done
echo "published $(wc -c < "$STATE/peers.json") bytes for: $NODES"
