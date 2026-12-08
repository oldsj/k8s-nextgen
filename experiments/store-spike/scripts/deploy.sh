#!/usr/bin/env bash
# Deploy the store StatefulSet. Needs experiments/local.env.
set -euo pipefail
cd "$(dirname "$0")/.."
source ../local.env
sed "s/__NODE__/$SPIKE_NODE/" k8s/store.yaml | kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" apply -f -
