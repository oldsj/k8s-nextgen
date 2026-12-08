#!/bin/bash
# Reruns the spike's key results on the cluster node: one boot, one snapshot/restore per hypervisor, one live migration.
# From the repository root:  experiments/microvm-spike/rerun.sh
# Needs: experiments/local.env (SPIKE_KCTX, SPIKE_NODE, SPIKE_NS), Go (to build memload), envsubst. Takes the benchmark lock.
set -e
cd "$(dirname "$0")"; source ../local.env
K() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
if ! K get pod mvm-node >/dev/null 2>&1; then
  envsubst < node-pod.yaml | K apply -f -; K wait --for=condition=Ready pod/mvm-node --timeout=180s
  (cd memload && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o /tmp/memload .)
  K cp /tmp/memload mvm-node:/usr/local/bin/memload
  for f in mkimg.sh net.sh lib.sh setup.sh q1boot.sh q1snap.sh q2mig.sh; do K cp $f mvm-node:/work/$f; done
  K exec mvm-node -- bash -c 'chmod +x /usr/local/bin/memload; bash /work/setup.sh'
fi
until K create configmap bench-lock --from-literal=owner=microvm 2>/dev/null; do sleep 10; done
trap 'K delete configmap bench-lock' EXIT
K exec mvm-node -- bash -c 'N=1 bash /work/q1boot.sh'                               # hv run boot_to_ready_s init_uptime pg_uptime
K exec mvm-node -- bash -c 'NS=1 bash /work/q1snap.sh fc 1024 idle'                  # SNAP/RESTORE lines
K exec mvm-node -- bash -c 'NS=1 bash /work/q1snap.sh ch 1024 idle'
K exec mvm-node -- bash -c 'bash /work/q2mig.sh rerun 2048 1434 0 0 300 | grep RESULT'  # CH live migration under pgbench
