#!/usr/bin/env bash
# Runs one timed layoutbench case in the store-layout pod under the shared
# benchmark lock. Usage: ./run.sh <layout A|B|BJ> <size homelab|5k> [phases] [mig rows|sql] [tag]
# The seed files must exist (see seed.sh). Results land in /data/results and are copied to results/.
set -euo pipefail
cd "$(dirname "$0")"
source ../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
L=$1; S=$2; PH=${3:-write,read,ddl,mig,asof}; MIG=${4:-rows}; TAG=${5:-$L-$S-$MIG}
if [ "${LOCKED:-}" != 1 ]; then
  source ./lock.sh; take_lock
  trap release_lock EXIT
fi
BIN=${BIN:-/data/bin/layoutbench}
if [ "$PH" = schema ] || [ "$PH" = shapes-scale ] || [ "$PH" = cluster ]; then
  # schema size (S = number of kinds) or the union/list/map example at scale (S = services)
  $K exec store-layout -- bash -c "rm -f /data/results/$TAG.txt && timeout ${MAXS:-540} $BIN $PH -layout $L -kinds $S -db /data/work-$PH.db -out /data/results/$TAG"
else
  $K exec store-layout -- bash -c "rm -f /data/work.db* /data/results/$TAG.txt && cp /data/seed/$L-$S.db /data/work.db && sync && timeout ${MAXS:-540} $BIN bench -layout $L -size $S -db /data/work.db -phases $PH -mig $MIG -out /data/results/$TAG"
fi
if [ "${LOCKED:-}" != 1 ]; then release_lock; trap - EXIT; fi
mkdir -p results
$K cp store-layout:/data/results/$TAG.txt results/$TAG.txt >/dev/null
$K cp store-layout:/data/results/$TAG-eqp.txt results/$TAG-eqp.txt >/dev/null 2>&1 || true
