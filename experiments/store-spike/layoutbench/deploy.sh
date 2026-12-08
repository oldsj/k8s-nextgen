#!/usr/bin/env bash
# Creates the store-layout pod and PVC, builds layoutbench and copies it in.
set -euo pipefail
cd "$(dirname "$0")"
source ../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
sed "s/NODE/$SPIKE_NODE/" pod.yaml | $K apply -f -
$K wait --for=condition=Ready pod/store-layout --timeout=180s
OUT=$(mktemp -d)/layoutbench
GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o "$OUT" .
$K exec store-layout -- mkdir -p /data/bin /data/results
$K cp "$OUT" store-layout:/data/bin/layoutbench
