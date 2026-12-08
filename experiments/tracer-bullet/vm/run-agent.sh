#!/usr/bin/env bash
# Run the node agent as root in the OrbStack machine, in the background.
#   vm/run-agent.sh start [binary] [server]   start (binary defaults to bin/tb-linux-arm64)
#   vm/run-agent.sh kill                      kill the agent only; containers keep running (restart test)
#   vm/run-agent.sh stop                      kill the agent, force-delete every tb-* container, wipe state
#   vm/run-agent.sh status | log [N]      log: since the last start, or the last N lines
# Paths on the laptop are visible at the same path inside the machine.
set -euo pipefail
M=${TB_MACHINE:-nextgen-node}
HERE=$(cd "$(dirname "$0")/.." && pwd)
cmd=${1:-}
in_vm() { orb -m "$M" -u root bash -c "R='runsc --root /run/tb-runsc'; $1"; }   # same runsc root as the agent

kill_agent='if [ -f /var/lib/tb/agent.pid ]; then p=$(cat /var/lib/tb/agent.pid); kill $p 2>/dev/null || true; for i in $(seq 20); do kill -0 $p 2>/dev/null || break; sleep 0.1; done; kill -9 $p 2>/dev/null || true; rm -f /var/lib/tb/agent.pid; fi'

case "$cmd" in
start)
  bin=${2:-$HERE/bin/tb-linux-arm64}
  server=${3:-http://host.orb.internal:7480}
  case "$bin" in /*) ;; *) bin=$PWD/$bin ;; esac
  [ -x "$bin" ] || { echo "no binary $bin" >&2; exit 1; }
  in_vm "$kill_agent; mkdir -p /var/lib/tb; echo \"--- start \$(date -u +%FT%T.%NZ) $bin\" >> /var/lib/tb/agent.log
    nohup setsid '$bin' agent --server '$server' --node '$M' ${TB_AGENT_FLAGS:-} >> /var/lib/tb/agent.log 2>&1 < /dev/null &
    echo \$! > /var/lib/tb/agent.pid; sleep 0.3; kill -0 \$(cat /var/lib/tb/agent.pid) && echo \"agent pid \$(cat /var/lib/tb/agent.pid), log /var/lib/tb/agent.log in $M\""
  ;;
kill)
  in_vm "$kill_agent; echo agent killed; \$R list -quiet | grep '^tb-' || true"
  ;;
stop)
  in_vm "$kill_agent
    for id in \$(\$R list -quiet | grep '^tb-'); do \$R kill \$id SIGKILL 2>/dev/null; \$R delete --force \$id; echo deleted \$id; done
    pkill -f '^runsc.* run --bundle /var/lib/tb/bundles/tb-' 2>/dev/null || true
    rm -rf /var/lib/tb/bundles/tb-* /var/lib/tb/state/tb-*
    for n in \$(ip netns list | awk '/^tb-/{print \$1}'); do ip netns del \$n; done
    for c in /sys/fs/cgroup/tb/tb-*; do [ -d \$c ] && rmdir \$c; done
    echo agent stopped, tb containers, namespaces and cgroups removed"
  ;;
status)
  in_vm "cat /var/lib/tb/agent.pid 2>/dev/null && ps -o pid,etime,cmd -p \$(cat /var/lib/tb/agent.pid) || echo no agent; \$R list"
  ;;
log)
  # everything since the last start, or the last N lines with a number
  if [ -n "${2:-}" ]; then in_vm "tail -n $2 /var/lib/tb/agent.log"
  else in_vm "awk '/^--- start/{buf=\"\"} {buf=buf \$0 \"\\n\"} END{printf \"%s\", buf}' /var/lib/tb/agent.log"; fi
  ;;
*) sed -n '2,8p' "$0"; exit 2 ;;
esac
