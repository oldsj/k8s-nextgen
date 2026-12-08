# Shared benchmark lock (see OVERNIGHT.md): retry every 10 s, never re-take within 120 s of a release.
STAMP=${TMPDIR:-/tmp}/store-layout-lock-released
take_lock() {
  if [ -f "$STAMP" ]; then
    local wait=$(( 120 - ($(date +%s) - $(cat "$STAMP")) )); [ $wait -gt 0 ] && { echo "cooldown $wait s"; sleep $wait; }
  fi
  until $K create configmap bench-lock --from-literal=owner=store-layout >/dev/null 2>&1; do
    ts=$($K get configmap bench-lock -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
    if [ -n "$ts" ] && [ $(( $(date -u +%s) - $(date -u -j -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -u -d "$ts" +%s) )) -gt 1800 ]; then
      echo "lock older than 30 min, taking it"; $K delete configmap bench-lock; continue
    fi
    sleep 10
  done
}
release_lock() { $K delete configmap bench-lock >/dev/null 2>&1 || true; date +%s > "$STAMP"; }
