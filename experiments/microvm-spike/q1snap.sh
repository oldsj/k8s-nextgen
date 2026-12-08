#!/bin/bash
# Q1(b): snapshot and restore. Usage: [NS=n] q1snap.sh ch|fc MEM_MIB idle|warm
# Boot once (warm: pgbench -i exists on the gold disk, then 60 s read-write). Then NS times: pause + snapshot (timed),
# reflink-copy both disks while paused, stop the VMM, restore once per mode (each onto a fresh reflink copy of that
# snapshot's disks), timing process start to first answered "select 1". The last mode's restored guest keeps running
# as the base for the next snapshot (CH runs copy last, so nothing depends on the deleted file); the snapshot is deleted.
source /work/lib.sh
NS=${NS:-3}; hv=$1; mem=$2; st=$3; n=$([ $hv = ch ] && echo A || echo F)
MODES=${MODES:-$([ $hv = ch ] && echo "ondemand copyonwrite copy" || echo File)}
D=/work/snap; rm -rf $D; mkdir -p $D
cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4
load() { if [ $st = warm ]; then pgbench -n -h 10.78.0.2 -c 4 -j 2 -T $1 >/dev/null 2>&1; else sleep $1; fi; }
t0=$(now); if [ $hv = ch ]; then ch_start hA A ${mem}M 2; else fc_start hA F $mem 2; fi; wait_pg $t0 >/dev/null
if [ $st = warm ]; then load 60; else sleep 5; fi
for s in $(seq $NS); do
  d=$D/$s; mkdir -p $d; t0=$(now)
  if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/A.sock pause && $B/ch-remote --api-socket /tmp/A.sock snapshot file://$d
  else fcapi F PATCH /vm '{"state":"Paused"}'; fcapi F PUT /snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$d/state\",\"mem_file_path\":\"$d/mem\"}"; fi
  ts=$(el $t0); sync
  cp --reflink=always $I/$n-root.ext4 $D/root.$s; cp --reflink=always $I/$n-data.ext4 $D/data.$s
  app=$(du -s --apparent-size -m $d | cut -f1); alloc=$(du -s -m $d | cut -f1)
  echo "SNAP,$hv,$mem,$st,$s,$ts,$app,$alloc"; [ $s = 1 ] && ls -ls $d > /work/out/snapls-$hv-$mem-$st.txt
  if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi
  for m in $MODES; do
    cp --reflink=always $D/root.$s $I/$n-root.ext4; cp --reflink=always $D/data.$s $I/$n-data.ext4
    t0=$(now)
    if [ $hv = ch ]; then rm -f /tmp/A.sock; ip netns exec hA $B/cloud-hypervisor --api-socket /tmp/A.sock --restore source_url=file://$d,resume=true,memory_restore_mode=$m >/work/chA.out 2>&1 & echo $! >/work/A.pid
    else fc_bare hA F; fcapi F PUT /snapshot/load "{\"snapshot_path\":\"$d/state\",\"mem_backend\":{\"backend_path\":\"$d/mem\",\"backend_type\":\"File\"},\"resume_vm\":true}"; fi
    tq=$(wait_q $t0)
    t1=$(now); [ $st = warm ] && pgbench -n -S -h 10.78.0.2 -c 4 -j 2 -t 500 >/dev/null 2>&1; ta=$(el $t1)
    echo "RESTORE,$hv,$mem,$st,$s,$m,$tq,after2000ro=$ta"
    [ $m = $(echo $MODES | awk '{print $NF}') ] && break
    if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi
  done
  [ $hv = fc ] && { sleep 0.3; }   # FC File backend maps the mem file privately; keep it until the next restore replaces the guest
  [ $hv = ch ] && rm -rf $d $D/root.$s $D/data.$s
  [ $s -lt $NS ] && load 10
done
if [ $hv = ch ]; then pgstop; ch_stop A; else pgstop; fc_stop F; fi
rm -rf $D
