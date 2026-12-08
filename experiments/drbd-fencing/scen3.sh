#!/usr/bin/env bash
# scen3.sh: model rows 7 (W-g) and 5/8 (W-h).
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
W-g)   # model row 7: P+C | R+W. C can reach only P.
  at 5; cut_now "1-2 1-3 c2"; ( $NET cut 1 2 & $NET cut 1 3 & $NET cutc 2 & wait ); log "CUT applied"
  at 20; snap partitioned; replace rw 2
  at 35; snap before-heal; $NET heal; log HEAL; finish 10 ;;
W-h)   # model rows 5 and 8: W alone, C reaches only W (P+R | C+W)
  at 5; cut_now "1-3 2-3 c1 c2"; ( $NET cut 1 3 & $NET cut 2 3 & $NET cutc 1 & $NET cutc 2 & wait ); log "CUT applied"
  at 20; snap partitioned
  at 30; snap before-heal; $NET heal; log HEAL; finish 10 ;;
W-q)   # needs QMR=2 config: R lost; does P freeze? Then C lowers quorum-minimum-redundancy to 1 on P and W (C's grant).
  at 5; cut_now "1-2 2-3"; ( $NET cut 1 2 & $NET cut 2 3 & wait ); log "CUT applied"
  at 15; snap r-lost
  at 20; for n in 1 3; do vm $n "drbdadm resource-options --quorum-minimum-redundancy=1 rw 2>&1; echo rc=\$?"; done > "$RUN_DIR/c-grants-degraded.txt" 2>&1; log "C GRANT degraded: $(tr '\n' ' ' < "$RUN_DIR/c-grants-degraded.txt")"
  at 28; snap granted
  at 35; snap before-heal; $NET heal; log HEAL; finish 10 ;;
W-r|N-r)   # race sampling: P cut from R at a random point, from W (W config) and C after a random stagger 0-6 s;
           # C replaces at cut+10 s; heal at cut+18 s. Settings in run.env.
  R=$RES; J=$(python3 -c 'import random;print(round(random.uniform(2,3),3))'); G=$(python3 -c 'import random;print(round(random.uniform(0,6),2))')
  echo "JITTER=$J STAGGER=$G" >> "$RUN_DIR/run.env"
  at $J; cut_now "1-2 then stagger $G"; $NET cut 1 2; log "CUT 1-2 applied"
  python3 -c "import time;time.sleep($G)"; ( [ $R = rw ] && $NET cut 1 3 & $NET cutc 1 & wait ); log "CUT rest applied"
  at $(python3 -c "print($J+10)"); snap partitioned; replace $R 2; writer_start 2 30000
  at $(python3 -c "print($J+18)"); $NET heal; log HEAL
  [ $R = rn ] && { sleep 6; vm 1 "drbdadm secondary rn 2>&1; echo rc=\$?" > "$RUN_DIR/demote-stale-1.txt" 2>&1; log "C demote-stale 1"; }
  finish 6 40 ;;
D-c)   # dual primary for a move (P -> R) with C's fence-peer vote added to rw; cut P<->R only.
  ctl pending 2
  at 3; for n in 1 2 3; do vm $n "drbdadm net-options --allow-two-primaries=yes rw 2>&1; echo rc=\$?"; done > "$RUN_DIR/dual-on.txt" 2>&1; log "DUAL ON: $(tr '\n' ' ' < "$RUN_DIR/dual-on.txt")"
  try_primary rw 2; writer_start 2 30000
  at 8; snap dual
  at 12; cut_now "1-2"; $NET cut 1 2; log "CUT applied"
  at 25; snap partitioned
  at 40; snap before-heal; $NET heal; log HEAL; sleep 15; snap heal-15s; finish 1 20 ;;
esac
log "END $S"
