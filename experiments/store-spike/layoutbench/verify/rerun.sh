#!/usr/bin/env bash
# Independent rerun of the headline layout comparison (author's unchanged code, built as /data/bin/lb-orig).
# One lock hold runs each "round:layout" case once at the 5k (1,000,000-object) size, phases write,read,ddl,mig.
# Usage: ./rerun.sh 2:B 2:BJ 2:A 3:BJ 3:A 3:B
# A fresh copy of the seed is made before each case (staged before the hold for the first of each layout).
set -euo pipefail
cd "$(dirname "$0")"
source ../../../local.env
K="kubectl --context $SPIKE_KCTX -n $SPIKE_NS"
for c in "$@"; do L=${c#*:}; $K exec store-layout -- bash -c "test -f /data/v/$L.db || { cp /data/seed/$L-5k.db /data/v/$L.db; sync; }"; done
source ../lock.sh; NEED_MIN=${NEED_MIN:-10} take_lock; trap release_lock EXIT
echo "lock taken $(date +%H:%M:%S)"
for c in "$@"; do
  R=${c%%:*}; L=${c#*:}; T=r$R-$L
  $K exec store-layout -- bash -c "test -f /data/v/$L.db || { cp /data/seed/$L-5k.db /data/v/$L.db; sync; }; rm -f /data/v/res/$T.txt; timeout 400 /data/bin/lb-orig bench -layout $L -size 5k -db /data/v/$L.db -phases write,read,ddl,mig -mig rows -out /data/v/res/$T >/dev/null; rm -f /data/v/$L.db*"
  $K cp store-layout:/data/v/res/$T.txt results/$T.txt >/dev/null
  echo "$T done $(date +%H:%M:%S)"
done
release_lock; trap - EXIT
echo "lock released $(date +%H:%M:%S)"
