#!/usr/bin/env bash
# neg.sh : negatives and dual-primary runs, in order, with the config changes and recoveries they need.
source "$(dirname "$0")/lib.sh"
use() { local other=rn; [ $1 = rn ] && other=rw
  for n in 1 2 3; do vm $n "drbdadm down $other 2>/dev/null; true"; done
  for n in 1 2 3; do [ $1 = rn ] && [ $n = 3 ] && continue; vm $n "drbdadm status $1 >/dev/null 2>&1 || drbdadm up $1"; done; }
recover() {  # recover RES BAD : BAD discards its data after a split brain (DRBD guide 7.5)
  vm $2 "drbdadm secondary --force $1 2>&1; drbdadm disconnect $1; drbdadm connect --discard-my-data $1 2>&1; true"
  for n in 1 2 3; do [ $n = $2 ] && continue; vm $n "drbdadm connect $1 2>&1; true"; done; }
one() { "$D/$1" $2 > "$STATE/last-$2.out" 2>&1; d=$(ls -td "$D"/runs/$2-* | head -1); echo "$(basename $d) $(head -c 400 $d/verify.txt)"; }
for s in "$@"; do case $s in
  N-a) use rn; "$D/reset.sh" rn >/dev/null 2>&1; one scen.sh N-a ;;
  N-c2) use rn; "$D/mkconf.sh" dont-care >/dev/null 2>&1; for n in 1 2; do vm $n "drbdadm adjust rn"; done
        "$D/reset.sh" rn >/dev/null 2>&1; one scen2.sh N-c2; d=$(ls -td "$D"/runs/N-c2-* | head -1)
        recover rn 2; RUN_DIR=$d RES=rn NODES="1 2"; wait_synced 60; snap after-recover
        python3 "$D/verify.py" "$d" rn > "$d/verify-after-recover.txt"; echo "N-c2 after recover: $(head -c 400 $d/verify-after-recover.txt)"
        "$D/mkconf.sh" >/dev/null 2>&1; for n in 1 2; do vm $n "drbdadm adjust rn"; done ;;
  W-b2) use rw; "$D/reset.sh" rw >/dev/null 2>&1; one scen2.sh W-b2; d=$(ls -td "$D"/runs/W-b2-* | head -1)
        recover rw 2; RUN_DIR=$d RES=rw NODES="1 2 3"; wait_synced 60; snap after-recover
        python3 "$D/verify.py" "$d" rw > "$d/verify-after-recover.txt"; echo "W-b2 after recover: $(head -c 400 $d/verify-after-recover.txt)" ;;
  W-a-ioerr) use rw; NOQ=io-error "$D/mkconf.sh" >/dev/null 2>&1; for n in 1 2 3; do vm $n "drbdadm adjust rw"; done
        "$D/reset.sh" rw >/dev/null 2>&1; one scen.sh W-a-ioerr
        "$D/mkconf.sh" >/dev/null 2>&1; for n in 1 2 3; do vm $n "drbdadm adjust rw"; done ;;
  D-a|D-b) use rw; "$D/reset.sh" rw >/dev/null 2>&1; one scen2.sh $s ;;
esac; done
