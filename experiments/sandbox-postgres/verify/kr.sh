#!/bin/bash
# kr.sh <pod> <local script> [args] : copy a script into the pod and run it (context from experiments/local.env)
source "$(dirname "$0")/../../local.env"
pod=$1; f=$2; shift 2
k() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
d=/work/_v; [ "$pod" = sbpg-kata ] && d=/tmp/_v
k exec "$pod" -- mkdir -p $d && { [ "$pod" = sbpg-kata ] || k cp "$(dirname "$0")/vlib.sh" "$pod:$d/vlib.sh"; } && k cp "$f" "$pod:$d/$(basename $f)" && k exec "$pod" -- bash $d/$(basename $f) "$@"
