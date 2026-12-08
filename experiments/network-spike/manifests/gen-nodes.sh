#!/bin/sh
# Prints the four "node" pods. Usage: gen-nodes.sh n1 n2 n3 n4
for name in "$@"; do cat <<YAML
---
apiVersion: v1
kind: Pod
metadata:
  name: net-$name
  labels: {track: network, role: meshnode}
spec:
  restartPolicy: Never
  nodeSelector: {kubernetes.io/hostname: ${SPIKE_NODE}}
  terminationGracePeriodSeconds: 1
  containers:
  - name: node
    image: alpine:3.22
    command: ["/bin/sh","-c","apk add --no-cache iproute2 wireguard-tools nftables iperf3 iputils-ping tcpdump bind-tools socat curl >/tmp/apk.log 2>&1 && touch /tmp/ready; sleep infinity"]
    securityContext:
      capabilities: {add: [NET_ADMIN]}
      seccompProfile: {type: RuntimeDefault}
    resources:
      requests: {cpu: 50m, memory: 64Mi}
      limits: {cpu: 500m, memory: 512Mi}
YAML
done
