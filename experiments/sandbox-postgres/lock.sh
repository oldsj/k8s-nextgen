#!/bin/bash
# lock.sh take|drop : the shared benchmark lock (OVERNIGHT.md)
source "$(dirname "$0")/../local.env"
k() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
STAMP=/tmp/sbpg-lock-dropped
case $1 in
take) if [ -f $STAMP ]; then w=$(( 120 - ($(date +%s) - $(cat $STAMP)) )); [ $w -gt 0 ] && { echo "cool-down: waiting ${w}s after the last release" >&2; sleep $w; }; fi
      inwin() { m=$((10#$(date +%M))); [ $m -ge 30 ] && [ $m -le 49 ]; }   # holds only in minutes 30-59, 10 min max, ending by :59
      until inwin && k create configmap bench-lock --from-literal=owner=sandbox-postgres >/dev/null 2>&1; do
        ts=$(k get configmap bench-lock -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
        if [ -n "$ts" ] && [ $(( $(date -u +%s) - $(date -u -j -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -u -d "$ts" +%s) )) -gt 1800 ]; then
          echo "stale lock from $ts, taking it" >&2; k delete configmap bench-lock >/dev/null; continue; fi
        inwin || { sleep 10; continue; }
        echo "lock held by $(k get configmap bench-lock -o jsonpath='{.data.owner}' 2>/dev/null), waiting" >&2; sleep 10; done
      echo "lock taken $(date +%T)" >&2;;
drop) [ "$(k get configmap bench-lock -o jsonpath='{.data.owner}' 2>/dev/null)" = sandbox-postgres ] && k delete configmap bench-lock >/dev/null && date +%s > $STAMP && echo "lock dropped $(date +%T)" >&2;;
esac
