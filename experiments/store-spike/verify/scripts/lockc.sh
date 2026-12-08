#!/usr/bin/env bash
# take|release the shared benchmark lock as owner store, only in minutes 00-29.
source "$(dirname "$0")/../../../local.env"
K() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
if [ "$1" = release ]; then K delete configmap bench-lock; exit; fi
while true; do
  m=$((10#$(date +%M)))
  if [ $m -lt 25 ] && K create configmap bench-lock --from-literal=owner=store >/dev/null 2>&1; then echo "lock taken $(date +%H:%M:%S)"; exit 0; fi
  sleep 10
done
