#!/usr/bin/env bash
# Runs one timed layoutbench case in the store-layout pod under the shared
# benchmark lock. Usage: ./run.sh <layout A|B|BJ> <size homelab|5k> [phases] [mig rows|sql] [tag]
# The seed files must exist (see seed.sh). Results land in /data/results and are copied to results/.
set -euo pipefail
cd "$(dirname "$0")"
source ../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
L=$1; S=$2; PH=${3:-write,read,ddl,mig,asof}; MIG=${4:-rows}; TAG=${5:-$L-$S-$MIG}
until $K create configmap bench-lock --from-literal=owner=store-layout >/dev/null 2>&1; do
  ts=$($K get configmap bench-lock -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
  if [ -n "$ts" ] && [ $(( $(date -u +%s) - $(date -u -j -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -u -d "$ts" +%s) )) -gt 1800 ]; then
    echo "lock older than 30 min, taking it"; $K delete configmap bench-lock; continue
  fi
  echo "waiting for bench-lock ($($K get configmap bench-lock -o jsonpath='{.data.owner}' 2>/dev/null))"; sleep 30
done
trap '$K delete configmap bench-lock >/dev/null 2>&1 || true' EXIT
$K exec store-layout -- bash -c "rm -f /data/work.db* /data/results/$TAG.txt && cp /data/seed/$L-$S.db /data/work.db && sync && /data/bin/layoutbench bench -layout $L -size $S -db /data/work.db -phases $PH -mig $MIG -out /data/results/$TAG"
$K delete configmap bench-lock >/dev/null 2>&1 || true
trap - EXIT
mkdir -p results
$K cp store-layout:/data/results/$TAG.txt results/$TAG.txt >/dev/null
$K cp store-layout:/data/results/$TAG-eqp.txt results/$TAG-eqp.txt >/dev/null 2>&1 || true
