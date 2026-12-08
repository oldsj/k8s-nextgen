# Sourced by every script. Context, namespace and node come from experiments/local.env.
HERE=$(cd "$(dirname "$0")/.." && pwd)
. "$HERE/../local.env"
export SPIKE_NODE
STATE=${STATE:-/tmp/network-spike-state}
mkdir -p "$STATE"
kc() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
ex() { p=$1; shift; kc exec "net-$p" -- sh -c "$*"; }
# The cluster's random ULA /48, made once and kept in $STATE (never in the repo).
if [ ! -s "$STATE/prefix" ]; then
  r=$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')
  echo "fd${r:0:2}:${r:2:4}:${r:6:4}" > "$STATE/prefix"
fi
P=$(cat "$STATE/prefix")
ip_of() { kc get pod "net-$1" -o jsonpath='{.status.podIP}'; }
num() { echo "${1#n}"; }
# Background processes in a pod, tracked by a pid file /tmp/<name>.pid; output in /tmp/<name>.log.
bgrun() { local p=$1 name=$2; shift 2; ex $p "[ -f /tmp/$name.pid ] && kill \$(cat /tmp/$name.pid) 2>/dev/null; nohup $* > /tmp/$name.log 2>&1 & echo \$! > /tmp/$name.pid"; }
bgstop() { ex $1 "[ -f /tmp/$2.pid ] && kill -INT \$(cat /tmp/$2.pid) 2>/dev/null; rm -f /tmp/$2.pid; true"; }
# The shared benchmark lock (see the overnight rules). lock_take waits; lock_drop releases.
# Time slices: other tracks may START a hold only in minutes 30-59, a hold lasts at most 10 minutes
# and must end by the top of the hour, so start only in minutes 30-49.
lock_take() { while true; do
  m=$((10#$(date +%M)))
  if [ $m -ge 30 ] && [ $m -le 49 ] && kc create configmap bench-lock --from-literal=owner=network >/dev/null 2>&1; then break; fi
  ts=$(kc get configmap bench-lock -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)
  if [ $m -ge 30 ] && [ $m -le 49 ] && [ -n "$ts" ] && [ $(( $(date -u +%s) - $(date -u -j -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -u -d "$ts" +%s) )) -gt 1800 ]; then
    echo "lock older than 30 min, taking it"; kc delete configmap bench-lock >/dev/null; fi
  sleep 30; done; echo "bench lock taken $(date +%T)"; }
lock_drop() { kc delete configmap bench-lock >/dev/null 2>&1; echo "bench lock released $(date +%T)"; }
exi() { p=$1; shift; kc exec -i "net-$p" -- sh -c "$*"; }
