#!/usr/bin/env bash
# Remaining cluster measurements, split into holds of at most about 9 minutes each.
# Each hold waits for a free lock in minutes 30-59 with enough time left (NEED_MIN), as lock.sh enforces.
cd "$(dirname "$0")"
V=/data/v
NEED_MIN=9 ./hold.sh \
  "cache-5k@300|cache -db $V/cacheA.db -caches 2000,65536,262144,1048576 -mmaps 0,2147483648 -iters 4 -inst 150000 -tenants 500 -prof $V/res/cache-reset.prof" \
  "cache-homelab@150|cache -db $V/cacheH.db -caches 2000,65536,1048576 -mmaps 0,2147483648 -iters 4 -inst 3000 -tenants 20"
NEED_MIN=9 ./hold.sh \
  "fair@200|fair -a /data/seed/A-5k.db -b $V/Bf.db -bj $V/BJf.db -runs 30" \
  "ddltx@200|ddltx -db $V/ddlA.db -iters 5 -inst 150000" \
  "revsm@100|revsm -db $V/kinds/revs"
NEED_MIN=7 ./hold.sh \
  "kindsm-A5000-noviews@180|kindsm -noviews -layout A -db $V/kinds/nvA-5000.db" \
  "kindsm-B5000-noviews@180|kindsm -noviews -nowrites -layout B -db $V/kinds/nvB-5000.db"
echo CHAIN-END
