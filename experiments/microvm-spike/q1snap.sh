#!/bin/bash
# Q1(b): snapshot and restore. Usage: q1snap.sh ch|fc MEM_MIB idle|warm
# One boot, 3 snapshots (each followed by resume and 10 s more of the same state), each snapshot
# paired with a reflink copy of both disks taken while the VM is paused, so every restore sees the disk it was taken with.
# Then each snapshot is restored once per mode. Prints CSV lines prefixed SNAP and RESTORE.
source /work/lib.sh
NS=${NS:-3}
hv=$1; mem=$2; st=$3; n=$([ $hv = ch ] && echo A || echo F)
MODES=${MODES:-$([ $hv = ch ] && echo "copy ondemand copyonwrite" || echo File)}
D=/work/snap; rm -rf $D; cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4; mkdir -p $D
load() { [ $st = warm ] && pgbench -n -h 10.78.0.2 -U postgres -c 4 -j 2 -T $1 >/dev/null 2>&1 || sleep $1; }
t0=$(now); if [ $hv = ch ]; then ch_start hA A ${mem}M 2; else fc_start hA F $mem 2; fi; wait_pg $t0 >/dev/null
if [ $st = warm ]; then
  psql -h 10.78.0.2 -U postgres -Atc "select count(*) from pgbench_branches" >/dev/null 2>&1 || pgbench -i -q -s 30 -h 10.78.0.2 -U postgres >/dev/null 2>&1
  load 60
else sleep 5; fi
for s in $(seq $NS); do
  mkdir -p $D/$s; t0=$(now)
  if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/A.sock pause && $B/ch-remote --api-socket /tmp/A.sock snapshot file://$D/$s
  else fcapi F PATCH /vm '{"state":"Paused"}'; fcapi F PUT /snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$D/$s/state\",\"mem_file_path\":\"$D/$s/mem\"}"; fi
  ts=$(el $t0)
  cp --reflink=always $I/$n-root.ext4 $D/$s/root.ext4; cp --reflink=always $I/$n-data.ext4 $D/$s/data.ext4
  app=$(du -s --apparent-size -m --exclude='*.ext4' $D/$s | cut -f1); alloc=$(du -s -m --exclude='*.ext4' $D/$s | cut -f1)
  echo "SNAP,$hv,$mem,$st,$s,$ts,$app,$alloc"
  if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/A.sock resume; else fcapi F PATCH /vm '{"state":"Resumed"}'; fi
  [ $s -lt $NS ] && load 10
done
[ $hv = ch ] && ch_stop A || fc_stop F
ls -ls $D/1 > /work/snapls-$hv-$mem-$st.txt
for s in $(seq $NS); do for m in $MODES; do
  cp --reflink=always $D/$s/root.ext4 $I/$n-root.ext4; cp --reflink=always $D/$s/data.ext4 $I/$n-data.ext4
  t0=$(now)
  if [ $hv = ch ]; then
    rm -f /tmp/A.sock; ip netns exec hA $B/cloud-hypervisor --api-socket /tmp/A.sock --restore source_url=file://$D/$s,resume=true,memory_restore_mode=$m >/work/chA.out 2>&1 & echo $! >/work/A.pid
  else
    fc_bare hA F; fcapi F PUT /snapshot/load "{\"snapshot_path\":\"$D/$s/state\",\"mem_backend\":{\"backend_path\":\"$D/$s/mem\",\"backend_type\":\"File\"},\"resume_vm\":true}"
  fi
  tq=$(wait_q $t0); echo "RESTORE,$hv,$mem,$st,$s,$m,$tq"
  # a short query workload right after restore shows the fault-in cost of lazy modes
  t1=$(now); [ $st = warm ] && pgbench -n -S -h 10.78.0.2 -U postgres -c 4 -j 2 -t 200 >/dev/null 2>&1; echo "AFTER,$hv,$mem,$st,$s,$m,$(el $t1)"
  [ $hv = ch ] && { $B/ch-remote --api-socket /tmp/A.sock pause; ch_stop A; } || { fcapi F PATCH /vm '{"state":"Paused"}'; fc_stop F; }
done; done
# leave the disks consistent with a clean Postgres: restore snapshot 3's disks
cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4
