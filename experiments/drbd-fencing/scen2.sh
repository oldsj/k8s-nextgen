#!/usr/bin/env bash
# scen2.sh NAME : negatives and the dual-primary window (supervisor's follow-up). Same output layout as scen.sh.
#   W-b2    as W-b, then `drbdadm primary --force` on R.
#   N-c2    as N-c, run after `mkconf.sh dont-care` + adjust (no fencing): `drbdadm primary rn` on R.
#   D-a     W config. allow-two-primaries switched on at run time, R promoted too, both write; then cut P<->R only.
#   D-b     as D-a, but cut P from R and W.
source "$(dirname "$0")/lib.sh"
NET=$D/net.sh
at() { local now; now=$(python3 -c 'import time;print(time.time())'); python3 -c "import time;time.sleep(max(0,$TW+$1-$now))"; }
cut_now() { CUT=$(ts); echo "CUT=$CUT" >> "$RUN_DIR/run.env"; log "CUT $*"; }
replace() { log "REPLACE $1 $2 begin"; ctl replace $1 $2 > "$RUN_DIR/replace-$2.txt" 2>&1; echo "rc=$?" >> "$RUN_DIR/replace-$2.txt"; log "REPLACE end: $(tr '\n' ' ' < "$RUN_DIR/replace-$2.txt")"; }
try_primary() { log "PRIMARY $2 $1 $3 begin"; vm $2 "echo T0 \$(date +%s.%N); drbdadm $3 primary $1 2>&1; echo rc=\$? \$(date +%s.%N)" > "$RUN_DIR/primary-$2$3.txt" 2>&1; log "PRIMARY end: $(tr '\n' ' ' < "$RUN_DIR/primary-$2$3.txt")"; }
finish() {
  sleep ${1:-10}; writers_stop; sleep 3
  wait_synced ${2:-40}; snap after; collect
  python3 "$D/verify.py" "$RUN_DIR" $RES $CUT | tee "$RUN_DIR/verify.txt"
  for f in "$RUN_DIR"/ack-*.log; do echo "$(basename $f): $(grep -c ^ACK $f) ACK, $(grep -c ^ERR $f) ERR, last: $(tail -1 $f)"; done | tee "$RUN_DIR/acks.txt"
  ctl show > "$RUN_DIR/ctl-state.json" 2>/dev/null; true
}
S=$1; RES=rw; case $S in N-*) RES=rn;; esac
run_begin $S $RES
snap before
TW=$(python3 -c 'import time;print(time.time())'); writer_start 1 0
case $S in
W-b2)
  at 5; cut_now "1-2 2-3 c1"; ( $NET cut 1 2 & $NET cut 2 3 & $NET cutc 1 & wait ); log "CUT applied"
  at 15; snap partitioned; replace rw 2; try_primary rw 2 --force; writer_start 2 30000
  at 30; snap before-heal; $NET heal; log HEAL; sleep 15; snap heal-15s; finish 1 20 ;;
N-c2)
  ctl degraded on
  at 5; cut_now "1-2"; $NET cut 1 2; log "CUT applied"
  at 15; snap degraded
  at 25; $NET cutc 1; log "CUTC 1"
  at 30; snap p-lost; try_primary rn 2; writer_start 2 30000
  at 45; snap before-heal; $NET heal; log HEAL; sleep 15; snap heal-15s; finish 1 20 ;;
D-a|D-b)
  at 3; for n in 1 2 3; do vm $n "drbdadm net-options --allow-two-primaries=yes rw 2>&1; echo rc=\$?"; done > "$RUN_DIR/dual-on.txt" 2>&1; log "DUAL ON: $(tr '\n' ' ' < "$RUN_DIR/dual-on.txt")"
  try_primary rw 2; writer_start 2 30000
  at 8; snap dual
  at 12; if [ $S = D-a ]; then cut_now "1-2"; $NET cut 1 2; else cut_now "1-2 1-3"; ( $NET cut 1 2 & $NET cut 1 3 & wait ); fi; log "CUT applied"
  at 25; snap partitioned
  at 40; snap before-heal; $NET heal; log HEAL; sleep 15; snap heal-15s; finish 1 20 ;;
esac
log "END $S"
