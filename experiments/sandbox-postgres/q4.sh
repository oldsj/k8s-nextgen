#!/bin/bash
# q4.sh : wake on first connection, all cells (node pod, under the bench lock)
cd /work
psql -h 10.77.1.2 -U postgres -qAtc "select pg_prewarm('pgbench_accounts'), pg_prewarm('pgbench_accounts_pkey')" >/dev/null
./wake.sh running a sb1 10.77.1.2 5
./wake.sh none i sb5 10.77.5.2 2
for m in proxy nfq; do
  for x in "a sb1 10.77.1.2 warm" "i sb5 10.77.5.2 idle"; do set -- $x
    ./wake.sh $m $1 $2 $3 5 | sed "s/^/$4 cache /"
    ./wake.sh $m $1 $2 $3 5 --direct-io=on | sed "s/^/$4 direct-io /"
  done
done
# a pre-created sandbox waiting for the image (the warm-pool idea), proxy only
PRECREATE=1 ./wake.sh proxy a sb1 10.77.1.2 5 | sed "s/^/warm precreated /"
PRECREATE=1 ./wake.sh proxy i sb5 10.77.5.2 5 | sed "s/^/idle precreated /"
# what the client sees when the restore is slow (DELAY adds seconds before the restore), idle image
for d in 0 1.5; do for m in proxy nfq drop; do DELAY=$d ./wake.sh $m i sb5 10.77.5.2 3 | sed "s/^/idle delay=$d /"; done; done
