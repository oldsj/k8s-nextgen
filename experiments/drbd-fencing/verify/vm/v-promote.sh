#!/bin/bash
# v-promote.sh RES T_FROM T_TO [PRIMARY_ARGS]: from epoch T_FROM, try "drbdadm primary" every 50 ms until it works
# or T_TO passes. Prints "P try t rc msg" lines and "PROMOTED t" on success.
RES=$1 F=$2 T=$3; shift 3
python3 -c "import time;time.sleep(max(0,$F-time.time()))"
while python3 -c "import time,sys;sys.exit(0 if time.time()<$T else 1)"; do
  m=$(drbdadm "$@" primary $RES 2>&1); rc=$?
  echo "P $(date +%s.%N) $rc $(echo "$m" | grep -m1 -E 'failed|Refus|quorum|need|Need' | tr -s ' ' | cut -c1-140)"
  [ $rc = 0 ] && { echo "PROMOTED $(date +%s.%N)"; exit 0; }
  sleep 0.05
done
echo "GAVEUP $(date +%s.%N)"; exit 1
