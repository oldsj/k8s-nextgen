#!/bin/bash
# vcons.sh [cycles] : checkpoint/restore under load with the verifier's own checks, then a CRASH (SIGKILL) and cold
# start on the same directory, checks again. Correctness only (no lock): timings printed are not used.
source /work/_v/vlib.sh; N=${1:-3}; H=$(ip_of 21)
setup c1 /work/vpg/c1 v1 21 10
for k in $(seq $N); do
  psql -h $H -qAtc "select pg_prewarm('pgbench_accounts')" >/dev/null
  load $H; sleep 4
  I=/work/vimg/c1-$k; rm -rf $I; mkdir -p $I
  t0=$(now); $R checkpoint --image-path=$I c1; echo "cycle $k checkpoint_rc=$? ms=$(ms $t0 $(now))"; unload
  A=$(cat /work/logs/acked.$H); echo "acked=$A pgbench: $(grep -oE 'aborted.*|connection to client lost' /work/logs/pgb.$H | head -1)"
  restore c1 /work/vb/c1 $I; waitup $H; echo "-- after restore"; checks $H $A
  A2=$(psql -h $H -Atc 'select max(id) from w')
  $R kill c1 KILL; sleep 0.5; $R delete -force c1
  $R run -detach -bundle /work/vb/c1 c1 > /work/logs/v-c1.out 2>&1; waitup $H
  echo "-- after SIGKILL and cold start (crash recovery): $(grep -cE 'not properly shut down|redo done' /work/logs/v-c1.out) recovery lines"; checks $H $A2
  rm -rf $I
done
