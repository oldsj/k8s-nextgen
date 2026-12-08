#!/bin/bash
# Reruns the key results: up, Q1, Q2 proof + a short rotation with the clean procedure, Q4, and a short Q6.
# Needs experiments/local.env. Takes about 15 minutes. Q6 takes the bench lock.
D=$(dirname "$0"); . "$D/lib.sh"
kc delete pod -l role=bench --ignore-not-found --wait=true
sh "$HERE/manifests/gen-nodes.sh" n1 n2 n3 n4 | kc apply -f - 2>&1 | grep -v Warning
kc wait --for=condition=Ready pod -l role=meshnode --timeout=180s
bash "$D/up.sh"
bash "$D/keys.sh"
bash "$D/q1-spoof.sh"
bash "$D/q2-proof.sh"
IOPTS="-kick ackreadd" bash "$D/q2-rotate.sh" rerun n1 n2 180 -ack
bash "$D/q4-deps.sh"
kc delete pod -l role=meshnode --wait=true
sh "$HERE/manifests/gen-bench.sh" | kc apply -f - 2>&1 | grep -v Warning
bash "$D/q6-bench.sh" 10 1   # takes the bench lock in an allowed slice
