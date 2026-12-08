#!/bin/sh
# Prints the two throughput pods for Q6 (1 CPU / 1 GiB limits each: the track's whole CPU budget).
for name in bench-a bench-b; do cat <<YAML
---
apiVersion: v1
kind: Pod
metadata:
  name: net-$name
  labels: {track: network, role: bench}
spec:
  restartPolicy: Never
  nodeSelector: {kubernetes.io/hostname: ${SPIKE_NODE}}
  terminationGracePeriodSeconds: 1
  containers:
  - name: node
    image: alpine:3.22
    command: ["/bin/sh","-c","apk add --no-cache iproute2 wireguard-tools iperf3 iputils-ping tcpdump >/tmp/apk.log 2>&1 && touch /tmp/ready; sleep infinity"]
    securityContext:
      capabilities: {add: [NET_ADMIN]}
      seccompProfile: {type: RuntimeDefault}
    resources:
      requests: {cpu: 100m, memory: 128Mi}
      limits: {cpu: "1", memory: 1Gi}
YAML
done
