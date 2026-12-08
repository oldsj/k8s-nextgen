#!/bin/bash
# Item 1: restore an OLD memory snapshot over a disk that moved on. Usage: v1stale.sh fc|ch
hv=$1; source /work/lib.sh; n=$([ $hv = ch ] && echo A || echo F); d=/work/snap-$hv; rm -rf $d; mkdir -p $d
q() { psql -qAt -h 10.78.0.2 -c "$1" 2>&1; }
ins() { for i in $(seq $1); do echo "insert into t(v) values('$2') returning id;"; done | psql -qAt -h 10.78.0.2 -v ON_ERROR_STOP=1 2>&1 | tail -1; }
start() { if [ $hv = ch ]; then ch_start hA $n 1G 2; else FCCACHE=Writeback fc_start hA $n 1024 2; fi; }
stop()  { if [ $hv = ch ]; then ch_stop $n; else fc_stop $n; fi; }
cp --sparse=always $I/data.gold $I/$n-data.ext4
t0=$(now); start; wait_q $t0 90 >/dev/null || { echo BOOT FAIL; tail $I/../ser$n.log; exit 1; }
q "create table t(id serial primary key, v text)"
echo "A: last acked id $(ins 100 before)"; q "checkpoint" >/dev/null
if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/$n.sock pause; $B/ch-remote --api-socket /tmp/$n.sock snapshot file://$d; $B/ch-remote --api-socket /tmp/$n.sock resume
else fcapi $n PATCH /vm '{"state":"Paused"}'; fcapi $n PUT /snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$d/state\",\"mem_file_path\":\"$d/mem\"}"; fcapi $n PATCH /vm '{"state":"Resumed"}'; fi
echo "snapshot taken: $(ls -la $d | tail -n +4 | awk '{print $5, $9}' | xargs)"
echo "B: last acked id $(ins 100 after)  count=$(q 'select count(*) from t')"
echo "disk sha before stop: $(sha256sum $I/$n-data.ext4 | cut -c1-12)"
pgstop; stop; echo "disk sha after clean stop: $(sha256sum $I/$n-data.ext4 | cut -c1-12)"
echo "== restore old snapshot over the current disk"
t0=$(now)
if [ $hv = ch ]; then rm -f /tmp/$n.sock; ip netns exec hA $B/cloud-hypervisor --api-socket /tmp/$n.sock --restore source_url=file://$d,resume=true >/work/ch$n.out 2>&1 & echo $! >/work/$n.pid
else fc_bare hA $n; echo "load: $(fcapi $n PUT /snapshot/load "{\"snapshot_path\":\"$d/state\",\"mem_backend\":{\"backend_path\":\"$d/mem\",\"backend_type\":\"File\"},\"resume_vm\":true}")"; fi
echo "first answer after $(wait_q $t0) s"; sleep 1
echo "VMM output: $(grep -i -E 'error|warn' /work/ch$n.out /work/ser$n.log 2>/dev/null | tail -3)"
echo "immediately: count=$(q 'select count(*) from t') max=$(q 'select max(id) from t')"
echo "new insert: $(ins 5 restored) ; checkpoint: $(q checkpoint || echo ok)"
for m in 1 2 3; do sleep 60; echo "after ${m} min: count=$(q 'select count(*) from t') max=$(q 'select max(id) from t') insert=$(ins 1 later$m) chk=$(q checkpoint)"; done
echo "guest pg.log errors: $(agent 'grep -c -i -E "error|panic|fatal" /tmp/pg.log; grep -i -E "error|panic|fatal" /tmp/pg.log | tail -3')"
echo "guest dmesg errors: $(agent 'dmesg | grep -i -E "ext4|error|corrupt" | tail -5')"
pgstop; stop
echo "e2fsck -fn on the data disk: $(e2fsck -fn $I/$n-data.ext4 2>&1 | tail -4 | xargs)"
echo "== cold boot on the same disk"
t0=$(now); start; wait_q $t0 90 >/dev/null
echo "cold boot: count=$(q 'select count(*) from t') max=$(q 'select max(id) from t') by v: $(q "select v,count(*) from t group by v order by 1" | xargs)"
echo "guest dmesg: $(agent 'dmesg | grep -i -E "ext4|error|corrupt" | tail -3')"
pgstop; stop
echo "== what the snapshot records about the disk"
ls -la $d
if [ $hv = ch ]; then jq -c '.disks' $d/config.json; grep -o -i -E '"(disk|path|generation|version|hash|serial|id)[a-z_]*"' $d/state.json | sort | uniq -c | head -20; rm -rf $d
else grep -a -o -E '[[:print:]]{5,}' $d/state | head -40 | xargs; rm -rf $d; fi
