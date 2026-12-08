#!/bin/bash
# Item 3: CH disk handover in a live migration hA -> hB with pgbench writes in flight. Usage: v3hand.sh normal|killdst
# Adapted from the author's q2disk.sh: 1 GiB guest, own data disk, strace -y on both VMMs, 2 ms fd/lock poll.
mode=$1; source /work/lib.sh; O=/work/v3-$mode; rm -rf $O; mkdir -p $O
cp --sparse=always $I/data.gold $I/A-data.ext4; ln -sf A-data.ext4 $I/B-data.ext4
t0=$(now); ch_start hA A 1G 2 -v; wait_q $t0 90 >/dev/null; SP=$(cat /work/A.pid)
pgbench -i -q -s 5 -h 10.78.0.2 >/dev/null 2>&1; echo "init done"
[ $mode = normal ] && { echo "== guest vulnerabilities"; agent "grep . /sys/devices/system/cpu/vulnerabilities/*" | sed "s|.*/||"; echo "== node vulnerabilities"; grep . /sys/devices/system/cpu/vulnerabilities/* | sed "s|.*/||"; }
TR=openat,close,fcntl,flock,pwrite64,pwritev,pwritev2,write,fsync,fdatasync,io_uring_enter
strace -f -tt -y -p $SP -e trace=$TR -o $O/src.st & STA=$!
rm -f /tmp/B.sock
ip netns exec hB strace -f -tt -y -e trace=$TR -o $O/dst.st $B/cloud-hypervisor --api-socket /tmp/B.sock -v >/work/chB.out 2>&1 &
for i in $(seq 200); do [ -S /tmp/B.sock ] && break; sleep 0.02; done
DP=$(pgrep -f "^/work/bin/cloud-hypervisor --api-socket /tmp/B.sock")
$B/ch-remote --api-socket /tmp/B.sock receive-migration receiver_url=tcp:0.0.0.0:6000 > $O/recv.out 2>&1 &
DINO=$(stat -L -c %i $I/A-data.ext4); ( while true; do ts=$(date +%H:%M:%S.%N); s=$(ls -l /proc/$SP/fd 2>/dev/null | grep -c 'A-data.ext4'); d=$(ls -l /proc/$DP/fd 2>/dev/null | grep -c 'A-data.ext4')
  echo "$ts src=$s dst=$d ofd=$(grep -c OFDLCK /proc/locks)"
  if [ $mode = killdst ] && [ "$d" -gt 0 ]; then kill -9 $DP; echo "$ts KILLED DST"; break; fi
  if [ $mode = killlock ] && [ "$d" -gt 0 ] && grep -q ":$DINO " /proc/locks; then kill -9 $DP; echo "$ts KILLED DST after it locked"; break; fi; sleep 0.002; done ) > $O/fdpoll.txt & PL=$!
for i in 1 2 3 4; do ( for j in $(seq 400); do psql -qAt -h 10.78.0.2 -c "insert into pgbench_history(tid,bid,aid,delta,mtime) values($i,1,$j,0,now()) returning aid" 2>&1 | sed "s/^/$(date +%T.%N) /"; done ) >> $O/acks$i.txt & done
pgbench -n -h 10.78.0.2 -c 4 -j 2 -T 20 > $O/load.out 2>&1 & LP=$!
sleep 6; ino0=$(stat -L -c %i $I/A-data.ext4); echo "before send: data-disk inode locks $(grep -c ":$ino0 " /proc/locks)"; echo "send at $(date +%T.%N)"
timeout 60 $B/ch-remote --api-socket /tmp/A.sock send-migration destination_url=tcp:10.78.0.12:6000,downtime_ms=300,timeout_s=30,timeout_strategy=ignore > $O/send.out 2>&1; echo "send rc=$? $(cat $O/send.out | tail -2)"
wait $LP; sleep 1; kill $PL $STA 2>/dev/null; sleep 3; pkill -9 -f "strace -f -tt -y -e"; sleep 1
echo "load: $(grep -E '^tps|abort|error' $O/load.out | tr '\n' ' ')"
echo "acked inserts: $(cat $O/acks*.txt | grep -c -E ' [0-9]+$'), errors: $(cat $O/acks*.txt | grep -v -c -E ' [0-9]+$')"
echo "src info: $(timeout 5 $B/ch-remote --api-socket /tmp/A.sock info 2>&1 | jq -c '{state}' 2>/dev/null)  src alive: $(kill -0 $SP 2>/dev/null && echo yes || echo no)"
echo "db answers: $(psql -qAt -h 10.78.0.2 -c 'select count(*) from pgbench_history' 2>&1)"
echo "data-disk fd poll transitions:"; awk '{k=$2" "$3; if (k!=p) print; p=k}' $O/fdpoll.txt | head -20
grep -E 'A-data' $O/src.st | grep -v io_uring | tail -8 > $O/src-disk.txt; grep -E 'A-data' $O/dst.st | grep -v io_uring | head -8 > $O/dst-disk.txt
echo "src disk syscalls (last):"; cat $O/src-disk.txt; echo "dst disk syscalls (first):"; cat $O/dst-disk.txt
echo "src last io_uring_enter: $(grep io_uring_enter $O/src.st | tail -1 | cut -c1-80)"; echo "dst first io_uring_enter: $(grep io_uring_enter $O/dst.st | head -1 | cut -c1-80)"
grep -h -i -E 'migrat|error|pause|lock' /work/chA.out | tail -6
ino=$(stat -L -c %i $I/A-data.ext4); rino=$(stat -L -c %i $I/A-root.ext4); echo "data-disk inode $ino locks in /proc/locks: $(grep -c ":$ino " /proc/locks); root-disk inode $rino locks: $(grep -c ":$rino " /proc/locks)"
echo "src lock held now: $(grep -c OFDLCK /proc/locks) OFD locks; src fds on data: $(ls -l /proc/$SP/fd 2>/dev/null | grep -c A-data)"
echo "src events: $(grep -o '"event":"[a-z-]*"' /work/evA.log | tail -6 | xargs)"
timeout 5 $B/ch-remote --api-socket /tmp/A.sock resume 2>&1 | tail -1; sleep 1; echo "after explicit resume: $(timeout 5 $B/ch-remote --api-socket /tmp/A.sock info 2>&1 | jq -r .state 2>/dev/null) db: $(psql -qAt -h 10.78.0.2 -c 'select count(*) from pgbench_history' 2>&1)"
pgstop; ch_stop A; timeout 5 $B/ch-remote --api-socket /tmp/B.sock shutdown-vmm >/dev/null 2>&1; pkill -9 -f "^/work/[b]in/(cloud-hypervisor|ch-remote)"
