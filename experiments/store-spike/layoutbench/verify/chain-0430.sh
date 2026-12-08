#!/usr/bin/env bash
# 04:30 window: schema costs without per-kind views, and one rerun of the author's tenant-clustering comparison.
cd "$(dirname "$0")"
V=/data/v
NEED_MIN=8 MAXS=400 ./hold.sh \
  "kindsm-A5000-noviews|kindsm -noviews -layout A -db $V/kinds/nvA-5000.db" \
  "kindsm-B5000-noviews|kindsm -noviews -nowrites -layout B -db $V/kinds/nvB-5000.db"
source ../../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
source ../lock.sh; NEED_MIN=6 take_lock; trap release_lock EXIT
echo "lock taken $(date +%H:%M:%S)"
$K exec store-layout -- bash -c "rm -rf $V/cl; timeout 360 /data/bin/lb-orig cluster -layout A,AC,B,BC -kinds 50000 -db $V/cl -out $V/res/cluster-v1 > /dev/null 2>&1; rm -rf $V/cl"
$K cp store-layout:$V/res/cluster-v1.txt results/cluster-v1.txt >/dev/null
release_lock; trap - EXIT
echo "cluster done, lock released $(date +%H:%M:%S)"
