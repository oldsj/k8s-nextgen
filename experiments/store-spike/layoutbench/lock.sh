# Shared benchmark lock (see OVERNIGHT.md): retry every 10 s, never re-take within 120 s of a release.
STAMP=${TMPDIR:-/tmp}/store-layout-lock-released
take_lock() {
  if [ -f "$STAMP" ]; then
    local wait=$(( 120 - ($(date +%s) - $(cat "$STAMP")) )); [ $wait -gt 0 ] && { echo "cooldown $wait s"; sleep $wait; }
  fi
  # time slices (OVERNIGHT.md): only minutes 30-59, a hold of at most 10 minutes, ending by the top of the hour
  local need=${NEED_MIN:-10}
  while :; do
    local m=$((10#$(date +%M)))
    if [ $m -ge 30 ] && [ $((m + need)) -le 59 ]; then break; fi
    sleep 10
  done
  until $K create configmap bench-lock --from-literal=owner=store-layout >/dev/null 2>&1; do
    ts=$($K get configmap bench-lock -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
    if [ -n "$ts" ] && [ $(( $(date -u +%s) - $(date -u -j -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -u -d "$ts" +%s) )) -gt 1800 ]; then
      echo "lock older than 30 min, taking it"; $K delete configmap bench-lock; continue
    fi
    sleep 10
    local m=$((10#$(date +%M)))
    if [ $m -lt 30 ] || [ $((m + ${NEED_MIN:-10})) -gt 59 ]; then take_lock; return; fi
  done
}
release_lock() { $K delete configmap bench-lock >/dev/null 2>&1 || true; date +%s > "$STAMP"; }
