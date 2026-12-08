#!/bin/bash
# Q5: scale to zero and wake on first connection. q5wake.sh fc|ch [N]
# A warm 1 GiB guest is snapshotted (FC File / CH ondemand) and stopped. A holder (socat) listens on 10.78.0.1:6432; on each
# connection it runs wake.sh (under flock: if no VMM runs, put the snapshot's disks back and restore) and then splices to
# the guest's 5432. The client times psql -c 'select 1' through the holder, from connect to answer.
source /work/lib.sh
hv=$1; N=${2:-5}; n=$([ $hv = ch ] && echo A || echo F); Z=/work/z; rm -rf $Z; mkdir -p $Z
cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4
t0=$(now); if [ $hv = ch ]; then ch_start hA A 1G 2; else fc_start hA F 1024 2; fi; wait_pg $t0 >/dev/null
pgbench -n -S -h 10.78.0.2 -c 4 -j 2 -T 10 >/dev/null 2>&1
mkdir -p $Z/s
if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/A.sock pause; $B/ch-remote --api-socket /tmp/A.sock snapshot file://$Z/s; ch_stop A
else fcapi F PATCH /vm '{"state":"Paused"}'; fcapi F PUT /snapshot/create "{\"snapshot_type\":\"Full\",\"snapshot_path\":\"$Z/s/state\",\"mem_file_path\":\"$Z/s/mem\"}"; fc_stop F; fi
cp --reflink=always $I/$n-root.ext4 $Z/root; cp --reflink=always $I/$n-data.ext4 $Z/data
cat > /work/wake.sh <<W
#!/bin/bash
# runs as the holder's EXEC child: stdin/stdout are the client connection, so all wake output goes to wake.err
exec 9>/work/wake.lock 2>>/work/wake.err; flock 9
{ source /work/lib.sh
if ! pgrep -f "^/work/[b]in/(cloud-hypervisor|firecracker)" >/dev/null; then
  cp --reflink=always $Z/root $I/$n-root.ext4; cp --reflink=always $Z/data $I/$n-data.ext4
  if [ $hv = ch ]; then rm -f /tmp/A.sock; ip netns exec hA setsid $B/cloud-hypervisor --api-socket /tmp/A.sock --restore source_url=file://$Z/s,resume=true,memory_restore_mode=ondemand >/work/chA.out 2>&1 < /dev/null 9>&- & echo \$! >/work/A.pid
  else rm -f /tmp/F.sock; ip netns exec hA setsid $B/firecracker --api-sock /tmp/F.sock >/work/serF.log 2>&1 < /dev/null 9>&- & echo \$! >/work/F.pid
    for i in \$(seq 200); do [ -S /tmp/F.sock ] && break; sleep 0.005; done
    curl -s --unix-socket /tmp/F.sock -X PUT http://localhost/snapshot/load -H 'Content-Type: application/json' -d '{"snapshot_path":"$Z/s/state","mem_backend":{"backend_path":"$Z/s/mem","backend_type":"File"},"resume_vm":true}' >/dev/null
  fi
  for i in \$(seq 1000); do timeout 0.1 bash -c 'exec 3<>/dev/tcp/10.78.0.2/5432' 2>/dev/null && break; sleep 0.005; done
fi; } >>/work/wake.err 2>&1 </dev/null
exec 9>&-
exec socat - TCP:10.78.0.2:5432
W
chmod +x /work/wake.sh
socat TCP-LISTEN:6432,bind=10.78.0.1,fork,reuseaddr EXEC:/work/wake.sh 2>>/work/wake.err & HP=$!
sleep 0.5
for r in $(seq $N); do
  t0=$(now); out=$(psql -h 10.78.0.1 -p 6432 -Atc 'select 1' 2>&1); echo "WAKE,$hv,$r,$(el $t0),$out"
  t0=$(now); out=$(psql -h 10.78.0.1 -p 6432 -Atc 'select 1' 2>&1); echo "WARM,$hv,$r,$(el $t0),$out"
  if [ $hv = ch ]; then $B/ch-remote --api-socket /tmp/A.sock pause; ch_stop A; else fcapi F PATCH /vm '{"state":"Paused"}'; fc_stop F; fi
  pkill -f "^/work/[b]in/(cloud-hypervisor|firecracker)"; sleep 0.5
done
kill $HP; pkill -f "[T]CP-LISTEN:6432"; rm -rf $Z
