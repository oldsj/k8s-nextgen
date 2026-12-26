#!/bin/bash
# Q1(c)/(d)/loop: correctness only (untimed).
# q1cons.sh load ch|fc   : snapshot under write load, restore, checks; clean stop, cold boot, checks again
# q1cons.sh stale        : FC: restore an old snapshot over a disk that moved on (negative case)
# q1cons.sh loop         : FC: data disk as a host block device (one loop device, detached at the end and in a trap)
source /work/lib.sh
checks() { local la=$1
  echo "  max(id)=$(psql -h 10.78.0.2 -Atc 'select max(id) from w') last_ack=$la rows=$(psql -h 10.78.0.2 -Atc 'select count(*) from w')"
  echo "  invariant=$(psql -h 10.78.0.2 -Atc "select (select sum(abalance) from pgbench_accounts)=(select sum(bbalance) from pgbench_branches) and (select sum(bbalance) from pgbench_branches)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history)")"
  echo "  amcheck=$(pg_amcheck -a --install-missing -h 10.78.0.2 >/work/amc.out 2>&1 && echo clean || { echo FAIL; head -3 /work/amc.out; })"; }
start() { local hv=$1; t0=$(now); if [ $hv = ch ]; then ch_start hA A 1G 2; else fc_start hA F 1024 2; fi; wait_pg $t0 >/dev/null; }
snap() { local hv=$1 d=$2; rm -rf $d; mkdir -p $d
  if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/A.sock pause; $B/ch-remote --api-socket /tmp/A.sock snapshot file://$d
  else fcapi F PATCH /vm '{"state":"Paused"}'; fcapi F PUT /snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$d/state\",\"mem_file_path\":\"$d/mem\"}"; fi; }
kill_vmm() { local hv=$1; if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi; }
restore() { local hv=$1 d=$2; t0=$(now)
  if [ $hv = ch ]; then rm -f /tmp/A.sock; ip netns exec hA $B/cloud-hypervisor --api-socket /tmp/A.sock --restore source_url=file://$d,resume=true >/work/chA.out 2>&1 & echo $! >/work/A.pid
  else fc_bare hA F; fcapi F PUT /snapshot/load "{\"snapshot_path\":\"$d/state\",\"mem_backend\":{\"backend_path\":\"$d/mem\",\"backend_type\":\"File\"},\"resume_vm\":true}"; fi
  echo "  restored, first answer after $(wait_q $t0) s"; }
gold() { local n=$1; cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4; }
case $1 in
load) hv=$2; n=$([ $hv = ch ] && echo A || echo F); gold $n; start $hv
  psql -h 10.78.0.2 -qc 'create table w(id serial primary key, t timestamptz default now())'
  rm -f /work/ack.log; (while true; do psql -h 10.78.0.2 -Atqc 'insert into w default values returning id' >> /work/ack.log 2>/dev/null || sleep 0.05; done) & WP=$!
  pgbench -n -h 10.78.0.2 -c 4 -j 2 -T 30 >/work/cons-pgb.out 2>&1 & PB=$!
  sleep 10; snap $hv /work/cons; la=$(tail -1 /work/ack.log); kill $WP $PB 2>/dev/null; pkill -f "insert into w"; pkill pgbench
  echo "$hv: snapshot under load taken, last acknowledged id $la ($(wc -l < /work/ack.log) acks)"
  kill_vmm $hv; restore $hv /work/cons; checks $la
  pgstop; kill_vmm $hv; echo "  clean stop, cold boot on the same disk"; start $hv; checks $la; pgstop; kill_vmm $hv ;;
stale) gold F; start fc
  psql -h 10.78.0.2 -qc 'create table w(id int primary key); insert into w select generate_series(1,100); checkpoint'
  snap fc /work/stale; kill_vmm fc; echo "snapshot S taken with 100 rows"
  start fc; psql -h 10.78.0.2 -qc 'insert into w select generate_series(101,200)'; pgbench -n -h 10.78.0.2 -c 2 -T 5 >/dev/null 2>&1
  echo "cold boot on the same disk: rows now $(psql -h 10.78.0.2 -Atc 'select count(*) from w')"; pgstop; kill_vmm fc
  restore fc /work/stale
  echo "after restoring S over the changed disk: rows $(psql -h 10.78.0.2 -Atc 'select count(*) from w')"
  echo "insert 201..300: $(psql -h 10.78.0.2 -Atc 'insert into w select generate_series(201,300)' 2>&1)"
  echo "checkpoint: $(psql -h 10.78.0.2 -Atc 'checkpoint' 2>&1)"
  echo "pgbench 10 s: $(pgbench -n -h 10.78.0.2 -c 2 -T 10 2>&1 | grep -E 'tps|abort|error|FATAL|PANIC' | head -3 | tr '\n' ' ')"
  echo "amcheck: $(pg_amcheck -a --install-missing -h 10.78.0.2 2>&1 | head -5 | tr '\n' ' ')"
  echo "guest kernel:"; agent 'dmesg | grep -iE "ext4|EXT4|error|corrupt" | tail -8'; agent 'tail -5 /tmp/pg.log'
  pgstop; kill_vmm fc; echo "cold boot after that:"; start fc
  echo "rows $(psql -h 10.78.0.2 -Atc 'select count(*), max(id) from w' 2>&1)"; agent 'dmesg | grep -iE "ext4|error" | tail -5; grep -iE "PANIC|FATAL|ERROR|redo" /tmp/pg.log | tail -5'
  echo "amcheck: $(pg_amcheck -a --install-missing -h 10.78.0.2 2>&1 | head -5 | tr '\n' ' ')"
  pgstop; kill_vmm fc ;;
loop) gold F; cp --reflink=always $I/F-data.gold /work/loopback.img
  losetup --help 2>&1 | grep -i autoclear
  # The node uses loop0-7; --find allocates loop8 in the kernel, whose node is missing from the pod's /dev: make the node (pod tmpfs only)
  L=$(losetup -f); [ -b $L ] || mknod $L b 7 ${L#/dev/loop}
  trap "losetup -d $L 2>/dev/null; echo trap: detached $L" EXIT
  LOOP=$(losetup --show $L /work/loopback.img) || { echo "losetup failed"; exit 1; }
  echo "loop device: $LOOP; $(losetup -l $LOOP | tail -1)"; ls -la $LOOP || exit 1
  fc_cfg F 1024 2 ""; sed -i "s#$I/F-data.ext4#$LOOP#" /work/F.json
  rm -f /tmp/F.sock; ip netns exec hA $B/firecracker --api-sock /tmp/F.sock --config-file /work/F.json >/work/serF.log 2>&1 & echo $! >/work/F.pid
  t0=$(now); wait_pg $t0 >/dev/null || { tail -5 /work/serF.log; }
  agent 'lsblk; mount | grep /pg'
  psql -h 10.78.0.2 -qc 'create table w(id serial primary key); insert into w select generate_series(1,50)'
  pgbench -n -h 10.78.0.2 -c 4 -T 20 >/dev/null 2>&1 & PB=$!; sleep 8
  snap fc /work/loopsnap; la=$(psql -h 10.78.0.2 -Atc 'select 1' 2>/dev/null); kill $PB; pkill pgbench
  echo "snapshot with block-device drive: $(ls -la /work/loopsnap | tail -2 | tr '\n' ' ')"; kill_vmm fc
  restore fc /work/loopsnap; echo "  rows $(psql -h 10.78.0.2 -Atc 'select count(*) from w')"; checks 50
  pgstop; kill_vmm fc
  losetup -d $LOOP && echo "detached $LOOP"; echo "still bound: $(losetup -l | grep -c loopback.img)"; trap - EXIT
  perl -e 'open(my $f,"<","/dev/loop-control") or die $!; my $r=ioctl($f,0x4C81,$ARGV[0]+0); print "LOOP_CTL_REMOVE $ARGV[0]: ",(defined $r ? "ok" : "failed $!"),"\n"' ${LOOP#/dev/loop}; ls /sys/block | grep -c loop ;;
esac
