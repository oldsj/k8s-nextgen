#!/bin/bash
# Q2 lead: when does the migration destination open and lock the disk, and does the source still write it then?
# One CH migration hA -> hB, 2 GiB guest, 1.4 GiB filled, pgbench read-write load. Both VMMs under strace with
# io_uring and AIO disabled on the disks so every disk write is a visible pwritev/pwrite64 syscall.
source /work/lib.sh
O=/work/out/disk; rm -rf $O; mkdir -p $O
cp --reflink=always $I/A-root.gold $I/A-root.ext4; cp --reflink=always $I/A-data.gold $I/A-data.ext4
export DISKOPT=",disable_io_uring=on,disable_aio=on"
t0=$(now); ch_start hA A 2048M 2 -v; wait_pg $t0 >/dev/null; SP=$(cat /work/A.pid)
agent "nohup memload -mode=fill -mib=1400 >/dev/null 2>&1 &"; sleep 4
strace -f -tt -p $SP -e trace=openat,close,fcntl,pwritev,pwrite64,pwritev2,fsync,fdatasync,write -o $O/src.strace & STA=$!
rm -f /tmp/B.sock /work/evB.log
ip netns exec hB strace -f -tt -e trace=openat,close,fcntl,pwritev,pwrite64,pwritev2,fsync,fdatasync,write -o $O/dst.strace \
  $B/cloud-hypervisor --api-socket /tmp/B.sock --event-monitor path=/work/evB.log -v >/work/chB.out 2>&1 &
for i in $(seq 200); do [ -S /tmp/B.sock ] && break; sleep 0.02; done
DP=$(pgrep -f "^/work/bin/cloud-hypervisor --api-socket /tmp/B.sock")
$B/ch-remote --api-socket /tmp/B.sock receive-migration receiver_url=tcp:0.0.0.0:6000 >/dev/null 2>&1 &
# poll both processes' fds on the data disk and the kernel's lock table every 5 ms
( while true; do ts=$(date +%H:%M:%S.%N); for p in $SP $DP; do
    f=$(ls -l /proc/$p/fd 2>/dev/null | grep -c 'A-data.ext4'); echo "$ts pid=$p data_fds=$f"; done
    echo "$ts locks: $(grep -c . /proc/locks) $(awk '$2=="OFDLCK"' /proc/locks | wc -l) ofd"; sleep 0.005; done ) > $O/fdpoll.txt & PL=$!
pgbench -n -h 10.78.0.2 -c 4 -j 2 -T 25 > $O/load.out 2>&1 & LP=$!
sleep 8; date +%H:%M:%S.%N > $O/send.txt
$B/ch-remote --api-socket /tmp/A.sock send-migration destination_url=tcp:10.78.0.12:6000,downtime_ms=300,timeout_s=60,timeout_strategy=ignore
wait $LP; sleep 1; kill $PL; kill $STA 2>/dev/null
cp /work/chA.out /work/chB.out /work/evA.log /work/evB.log $O/
echo "load: $(grep -E '^tps|abort|error' $O/load.out | tr '\n' ' ')"
pgstop; $B/ch-remote --api-socket /tmp/B.sock shutdown-vmm >/dev/null 2>&1; pkill -f "^/work/[b]in/cloud-hypervisor"
echo ALLDONE
