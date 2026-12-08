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
