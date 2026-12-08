#!/bin/bash
# vpair.sh : restore an image over a volume copy taken (a) at the same paused instant (control),
# (b) about 2 s EARLIER than the image, (c) about 2 s LATER than the image. Live checks, then crash restart and checks.
source /work/_v/vlib.sh; H=$(ip_of 22)
setup c2 /work/vpg/c2 v2 22 5
run_case() { # run_case <label> <snapdir> <image>
  local L=$1 S=$2 I=$3; stopc c2 KILL; bundle /work/vb/c2-$L $S v2
  echo "== case $L: restore onto copy $S"; restore c2 /work/vb/c2-$L $I; waitup $H 10000
  echo "-- live after restore"; checks $H $ACK
  local m=$(psql -h $H -Atc 'select max(id) from w')
  psql -h $H -Atc "select 'live_count_w='||count(*) from w"
  $R kill c2 KILL; sleep 0.5; $R delete -force c2; $R run -detach -bundle /work/vb/c2-$L c2 > /work/logs/v-c2-$L.out 2>&1; waitup $H 30000
  echo "-- after crash restart (acked before image=$ACK, max after restore writes=$m)"; grep -E 'PANIC|FATAL|invalid|redo done|could not' /work/logs/v-c2-$L.out | head -4; checks $H $m
  stopc c2 INT; }
# (a) control: pause, copy, checkpoint --leave-running, resume
load $H; sleep 3; $R pause c2; ACK=$(cat /work/logs/acked.$H); snap /work/vpg/c2 /work/vpg/c2-same; I=/work/vimg/c2-a; rm -rf $I; mkdir -p $I
$R checkpoint --leave-running --image-path=$I c2; $R resume c2; sleep 1; unload; echo "acked at pause=$ACK, at end of load=$(cat /work/logs/acked.$H)"
run_case same /work/vpg/c2-same $I
# (b) disk copy EARLIER than the image
$R delete -force c2 2>/dev/null; $R run -detach -bundle /work/vb/c2 c2 > /work/logs/v-c2.out 2>&1; waitup $H 30000
load $H; sleep 3; $R pause c2; snap /work/vpg/c2 /work/vpg/c2-early; $R resume c2; sleep 2
I=/work/vimg/c2-b; rm -rf $I; mkdir -p $I; $R checkpoint --image-path=$I c2; unload; ACK=$(cat /work/logs/acked.$H); echo "acked before image=$ACK"
run_case early /work/vpg/c2-early $I
# (c) disk copy LATER than the image
$R delete -force c2 2>/dev/null; $R run -detach -bundle /work/vb/c2 c2 > /work/logs/v-c2.out 2>&1; waitup $H 30000
load $H; sleep 3; I=/work/vimg/c2-c; rm -rf $I; mkdir -p $I; $R checkpoint --leave-running --image-path=$I c2; ACK=$(cat /work/logs/acked.$H); echo "acked at image=$ACK"; sleep 2
$R pause c2; snap /work/vpg/c2 /work/vpg/c2-late; $R resume c2; unload; echo "acked at copy=$(cat /work/logs/acked.$H)"
run_case late /work/vpg/c2-late $I
rm -rf /work/vimg/c2-*
