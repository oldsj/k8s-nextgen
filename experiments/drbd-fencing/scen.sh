#!/usr/bin/env bash
# scen.sh NAME : runs one partition scenario from PLAN.md and saves everything under runs/NAME-k/.
# Needs: ctl.py serve running on the laptop, resources created (setup.sh).
source "$(dirname "$0")/lib.sh"
NET=$D/net.sh
at() { local now; now=$(python3 -c 'import time;print(time.time())'); python3 -c "import time;time.sleep(max(0,$TW+$1-$now))"; }
cut_now() { CUT=$(ts); echo "CUT=$CUT" >> "$RUN_DIR/run.env"; log "CUT $*"; }
replace() { log "REPLACE $1 $2 begin"; ctl replace $1 $2 > "$RUN_DIR/replace-$2.txt" 2>&1; echo "rc=$?" >> "$RUN_DIR/replace-$2.txt"; log "REPLACE end: $(tr '\n' ' ' < "$RUN_DIR/replace-$2.txt")"; }
try_primary() { log "PRIMARY $2 $1 begin"; vm $2 "echo T0 \$(date +%s.%N); drbdadm $3 primary $1 2>&1; echo rc=\$? \$(date +%s.%N)" > "$RUN_DIR/primary-$2$3.txt" 2>&1; log "PRIMARY end: $(tr '\n' ' ' < "$RUN_DIR/primary-$2$3.txt")"; }
finish() {
  sleep ${1:-10}; writers_stop; sleep 3
  wait_synced 90; snap after; collect
  python3 "$D/verify.py" "$RUN_DIR" $RES $CUT | tee "$RUN_DIR/verify.txt"
  for f in "$RUN_DIR"/ack-*.log; do echo "$(basename $f): $(grep -c ^ACK $f) ACK, $(grep -c ^ERR $f) ERR, last: $(tail -1 $f)"; done | tee "$RUN_DIR/acks.txt"
  ctl show > "$RUN_DIR/ctl-state.json" 2>/dev/null; true
}
readprobe() { vm 1 "rm -f /var/tmp/readprobe.log; nohup setsid sh -c 'echo RS \$(date +%s.%N); dd if=$DEV of=/dev/null bs=4096 count=1 skip=5 iflag=direct 2>&1; echo RE rc=\$? \$(date +%s.%N)' > /var/tmp/readprobe.log 2>&1 < /dev/null & true"; log "READPROBE on 1 started"; }
readprobe_get() { vm 1 "cat /var/tmp/readprobe.log" > "$RUN_DIR/readprobe.txt" 2>&1; }
S=$1; RES=rw; case $S in N-*) RES=rn;; esac
run_begin $S $RES
snap before
TW=$(python3 -c 'import time;print(time.time())'); writer_start 1 0
case $S in
W-a|W-a-ioerr)   # P cut from R, W and C. C replaces with R.
  at 5; cut_now "1-2 1-3 c1"; ( $NET cut 1 2 & $NET cut 1 3 & $NET cutc 1 & wait ); log "CUT applied"
  at 15; snap partitioned; replace rw 2; writer_start 2 30000
  at 20; readprobe
  at 45; readprobe_get; snap before-heal; $NET heal; log HEAL; sleep 3; vm 1 "cat /var/tmp/readprobe.log" > "$RUN_DIR/readprobe-after-heal.txt"; finish 12 ;;
W-e)   # only P<->R cut (both still see W), C cut from P; C tries to replace with R while P lives.
  at 5; cut_now "1-2 c1"; ( $NET cut 1 2 & $NET cutc 1 & wait ); log "CUT applied"
  at 15; snap partitioned; replace rw 2; writer_start 2 30000
  at 45; snap before-heal; $NET heal; log HEAL; finish 10 ;;
W-f)   # every pair cut (P, R, W each alone), C cut from P; C tries R.
  at 5; cut_now "all"; ( $NET cut 1 2 & $NET cut 1 3 & $NET cut 2 3 & $NET cutc 1 & wait ); log "CUT applied"
  at 15; snap partitioned; replace rw 2; writer_start 2 30000
  at 45; snap before-heal; $NET heal; log HEAL; finish 10 ;;
W-b)   # P+W | R+C. C tries to replace with R.
  at 5; cut_now "1-2 2-3 c1"; ( $NET cut 1 2 & $NET cut 2 3 & $NET cutc 1 & wait ); log "CUT applied"
  at 15; snap partitioned; replace rw 2; writer_start 2 30000
  at 45; snap before-heal; $NET heal; log HEAL; finish 10 ;;
W-b2)  # as W-b, then force on R
  at 5; cut_now "1-2 2-3 c1"; ( $NET cut 1 2 & $NET cut 2 3 & $NET cutc 1 & wait ); log "CUT applied"
  at 15; snap partitioned; replace rw 2; try_primary rw 2 --force; writer_start 2 30000
  at 30; snap before-heal; $NET heal; log HEAL; finish 15 ;;
W-c)   # R lost; P runs on with W; then P lost (cut from W), R rejoins W; try to promote R.
  at 5; cut_now "1-2 2-3"; ( $NET cut 1 2 & $NET cut 2 3 & wait ); log "CUT applied"
  at 15; snap degraded
  at 25; $NET cut 1 3; log "CUT 1-3"; $NET heal2 2 3; log "HEAL 2-3"
  at 35; snap r-rejoined-w; try_primary rw 2; writer_start 2 30000
  at 50; snap before-heal; $NET heal; log HEAL; finish 15 ;;
W-c2|W-c3)   # as W-c, but R (W-c2) or R and W (W-c3) restart their DRBD resource before the promotion attempt.
  at 5; cut_now "1-2 2-3"; ( $NET cut 1 2 & $NET cut 2 3 & wait ); log "CUT applied"
  at 15; snap degraded
  at 25; $NET cut 1 3; log "CUT 1-3"; $NET heal2 2 3; log "HEAL 2-3"
  at 30; vm 2 "drbdadm down rw; drbdadm up rw"; log "RESTART rw on 2"
  [ $S = W-c3 ] && { vm 3 "drbdadm down rw; drbdadm up rw"; log "RESTART rw on 3"; }
  at 40; snap r-restarted; try_primary rw 2; writer_start 2 30000
  at 55; snap before-heal; $NET heal; log HEAL; finish 15 ;;
N-d)   # no witness: C unreachable from P, then P cut from R.
  at 3; $NET cutc 1; log "CUTC 1"
  at 5; cut_now "1-2"; $NET cut 1 2; log "CUT applied"
  at 20; snap partitioned
  at 35; $NET heal2 1 2; log "HEAL 1-2"; sleep 8; $NET healc 1; log "HEALC 1"; finish 10 ;;
N-c|N-c2)   # P allowed degraded; R lost; P runs on; then P lost; R comes back; try to promote R.
  ctl degraded on
  at 5; cut_now "1-2"; $NET cut 1 2; log "CUT applied"
  at 15; snap degraded
  at 25; $NET cutc 1; log "CUTC 1 (P lost to C)"
  at 30; snap p-lost; replace rn 2; try_primary rn 2; writer_start 2 30000
  at 50; snap before-heal; $NET heal; log HEAL; finish 15 ;;
N-a)   # P cut from R and C. C replaces with R.
  at 5; cut_now "1-2 c1"; ( $NET cut 1 2 & $NET cutc 1 & wait ); log "CUT applied"
  at 15; snap partitioned; replace rn 2; writer_start 2 30000
  at 20; readprobe
  at 45; readprobe_get; snap before-heal; $NET heal; log HEAL; sleep 20; snap heal-20s
  log "C: demote-stale 1"; vm 1 "drbdadm secondary rn 2>&1; echo rc=\$?" > "$RUN_DIR/demote-stale-1.txt" 2>&1; log "DEMOTE end: $(tr '\n' ' ' < "$RUN_DIR/demote-stale-1.txt")"; finish 5 ;;
smoke)
  at 20; finish 1 ;;
smoke-cut)
  at 5; $NET cut 1 2; log "CUT 1-2"; at 12; snap cut; $NET heal; log HEAL; finish 5 ;;
esac
log "END $S"
