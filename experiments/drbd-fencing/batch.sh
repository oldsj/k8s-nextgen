#!/usr/bin/env bash
# batch.sh SCEN... : reset then run each scenario in turn; switches rw/rn as needed. Prints one verify line per run.
source "$(dirname "$0")/lib.sh"
use() {  # use RES : only RES up
  local other=rn; [ $1 = rn ] && other=rw
  for n in 1 2 3; do vm $n "drbdadm down $other 2>/dev/null; true"; done
  for n in 1 2 3; do [ $1 = rn ] && [ $n = 3 ] && continue; vm $n "drbdadm status $1 >/dev/null 2>&1 || drbdadm up $1"; done
}
for s in "$@"; do
  r=rw; case $s in N-*) r=rn;; esac
  use $r; "$D/reset.sh" $r > /dev/null 2>&1
  "$D/scen.sh" $s > "$STATE/last-$s.out" 2>&1
  d=$(ls -td "$D"/runs/$s-* | head -1); echo "$(basename $d) $(cat $d/verify.txt 2>/dev/null | head -1)"
done
