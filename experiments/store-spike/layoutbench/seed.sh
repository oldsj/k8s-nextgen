#!/usr/bin/env bash
# Seeds every layout and size in the store-layout pod (untimed, no lock needed).
set -euo pipefail
cd "$(dirname "$0")"
source ../../local.env
kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" exec store-layout -- bash -c 'mkdir -p /data/seed /data/results; for s in homelab 5k; do for L in A B BJ; do /data/bin/layoutbench seed -layout $L -size $s -db /data/seed/$L-$s.db -out /data/results/seed; done; done'
