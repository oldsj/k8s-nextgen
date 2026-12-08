#!/usr/bin/env bash
# kubectl in the spike namespace, context from experiments/local.env
source "$(dirname "$0")/../../../local.env"
exec kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"
