#!/usr/bin/env bash
# One lock hold running the given vb commands in the pod, one per argument, output appended to
# /data/v/res/<name>.txt and copied to results/. Usage: ./hold.sh "name[@seconds]|vb args" ...
set -euo pipefail
cd "$(dirname "$0")"
source ../../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
source ../lock.sh; NEED_MIN=${NEED_MIN:-10} take_lock; trap release_lock EXIT
echo "lock taken $(date +%H:%M:%S)"
for c in "$@"; do
  n=${c%%|*}; a=${c#*|}; t=${MAXS:-500}
  case $n in *@*) t=${n#*@}; n=${n%@*};; esac
  $K exec store-layout -- bash -c "timeout $t /data/bin/vb $a -out /data/v/res/$n.txt > /data/v/res/$n.log 2>&1 || echo FAILED >> /data/v/res/$n.txt" || true
  $K cp store-layout:/data/v/res/$n.txt results/$n.txt >/dev/null 2>&1 || true
  $K cp store-layout:/data/v/res/$n.log results/$n.log >/dev/null 2>&1 || true
  echo "$n done $(date +%H:%M:%S)"
done
release_lock; trap - EXIT
echo "lock released $(date +%H:%M:%S)"
