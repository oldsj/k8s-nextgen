#!/usr/bin/env bash
# 03:30 window: reruns (rounds 2 and 3), then the cache, fairness, DDL-in-tx and revisions measurements.
cd "$(dirname "$0")"
NEED_MIN=10 ./rerun.sh 2:B 2:BJ 2:A 3:BJ 3:A 3:B
V=/data/v
NEED_MIN=8 MAXS=400 ./hold.sh \
  "cache-5k|cache -db $V/cacheA.db -caches 2000,65536,262144,1048576 -mmaps 0,2147483648 -iters 4 -inst 150000 -tenants 500 -prof $V/res/cache-reset.prof" \
  "cache-homelab|cache -db $V/cacheH.db -caches 2000,65536,1048576 -mmaps 0,2147483648 -iters 4 -inst 3000 -tenants 20" \
  "fair|fair -a /data/seed/A-5k.db -b $V/Bf.db -bj $V/BJf.db -runs 30" \
  "ddltx|ddltx -db $V/ddlA.db -iters 5 -inst 150000" \
  "revsm|revsm -db $V/kinds/revs"
