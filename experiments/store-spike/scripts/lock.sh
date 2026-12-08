#!/usr/bin/env bash
# lock.sh acquire|release : the shared benchmark lock (see the overnight rules).
set -uo pipefail
source "$(dirname "$0")/../../local.env"
K() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
case $1 in
acquire)
  until K create configmap bench-lock --from-literal=owner=store >/dev/null 2>&1; do
    ts=$(K get configmap bench-lock -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
    owner=$(K get configmap bench-lock -o jsonpath='{.data.owner}' 2>/dev/null)
    if [ -n "$ts" ]; then
      age=$(( $(date -u +%s) - $(date -u -j -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -u -d "$ts" +%s) ))
      echo "lock held by $owner for ${age}s" >&2
      if [ "$age" -gt 1800 ]; then K delete configmap bench-lock >/dev/null; continue; fi
    fi
    sleep 10
  done
  echo "lock acquired" ;;
release)
  owner=$(K get configmap bench-lock -o jsonpath='{.data.owner}' 2>/dev/null)
  [ "$owner" = store ] && K delete configmap bench-lock >/dev/null && echo "lock released" ;;
esac
