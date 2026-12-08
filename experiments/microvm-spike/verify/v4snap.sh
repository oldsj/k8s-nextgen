#!/bin/bash
# Item 4: restore to first answer, 1 GiB idle guest, N runs. Like the author's q1snap.sh but without disk copies
# (5 GiB volume): the disks are symlinks to one image, and each restore goes over the disk the snapshot was taken with.
# Usage: v4snap.sh fc|ch N
hv=$1 N=${2:-1}; source /work/lib.sh; n=$([ $hv = ch ] && echo A || echo F); cd $I
rm -f $n-root.ext4 $n-data.ext4; ln -s rootfs.ext4 $n-root.ext4; ln -s pg30.gold $n-data.ext4
d=/work/snap4; for r in $(seq $N); do rm -rf $d; mkdir -p $d
  t0=$(now); if [ $hv = ch ]; then ch_start hA A 1024M 2; else fc_start hA F 1024 2; fi; wait_q $t0 90 >/dev/null; sleep 5
  t0=$(now); if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/A.sock pause && $B/ch-remote --api-socket /tmp/A.sock snapshot file://$d
  else fcapi F PATCH /vm '{"state":"Paused"}'; fcapi F PUT /snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$d/state\",\"mem_file_path\":\"$d/mem\"}"; fi
  ts=$(el $t0); if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi
  for m in $([ $hv = ch ] && echo "ondemand copy" || echo File); do t0=$(now)
    if [ $hv = ch ]; then rm -f /tmp/A.sock; ip netns exec hA $B/cloud-hypervisor --api-socket /tmp/A.sock --restore source_url=file://$d,resume=true,memory_restore_mode=$m >/work/chA.out 2>&1 & echo $! >/work/A.pid
    else fc_bare hA F; fcapi F PUT /snapshot/load "{\"snapshot_path\":\"$d/state\",\"mem_backend\":{\"backend_path\":\"$d/mem\",\"backend_type\":\"File\"},\"resume_vm\":true}"; fi
    echo "RESTORE,$hv,run=$r,mode=$m,snap_s=$ts,first_answer_s=$(wait_q $t0)"
    if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi; done
  pkill -9 -f "^/work/[b]in/(cloud-hypervisor|firecracker)"; sleep 0.3; rm -rf $d; done
