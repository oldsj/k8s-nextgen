#!/usr/bin/env bash
# Untimed preparation in the store-layout pod (no lock): copies of the seeds for the fairness, cache and
# DDL-in-transaction runs, and the fairness variants (virtual and stored generated columns).
set -euo pipefail
cd "$(dirname "$0")"
source ../../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
$K exec store-layout -- bash -c '
set -e; cd /data/v
for f in Bf:B BJf:BJ cacheA:A ddlA:A; do n=${f%%:*}; s=${f#*:}; test -f $n.db || cp /data/seed/$s-5k.db $n.db; done
test -f cacheH.db || cp /data/seed/A-homelab.db cacheH.db
sync
/data/bin/vb fairprep -b /data/v/Bf.db -bj /data/v/BJf.db -out /data/v/res/fairprep.txt
sync; ls -la /data/v; df -h /data'
