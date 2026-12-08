#!/bin/bash
# Chase the FC read-only gap seen in Q4: same guest, 2 vCPU, 10 s read-only pgbench, c4 and c8, inside and outside the guest,
# for FC and CH, with and without a virtio-mem device. Untimed (indicative) unless run under the lock.
source /work/lib.sh
T=${T:-10}
pbo() { pgbench -n -S -h 10.78.0.2 -c $1 -j $(( $1/2 )) -T $T 2>&1 | awk '/^tps/{printf "%.0f", $3}'; }
pbi() { agent "rm -f /tmp/pgb.out; nohup su postgres -c '/usr/lib/postgresql/17/bin/pgbench -h 127.0.0.1 -n -S -c $1 -j $(( $1/2 )) -T $T' > /tmp/pgb.out 2>&1 &" >/dev/null; sleep $T
  for i in $(seq 60); do agent "cat /tmp/pgb.out" > /tmp/pgb.host 2>/dev/null; grep -q '^tps' /tmp/pgb.host && break; sleep 1; done; awk '/^tps/{printf "%.0f", $3}' /tmp/pgb.host; }
for cfg in fc ch fc-vmem ch-vmem; do
  hv=${cfg%%-*}; n=$([ $hv = ch ] && echo A || echo F)
  cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4
  t0=$(now)
  case $cfg in fc) fc_start hA F 1024 2;; ch) ch_start hA A 1G 2;;
    fc-vmem) fc_start hA F 1024 2 ',"memory-hotplug":{"total_size_mib":2048}';; ch-vmem) ch_start hA A "1G,hotplug_method=virtio-mem,hotplug_size=2G" 2;; esac
  wait_pg $t0 >/dev/null
  echo "$cfg: out c4 $(pbo 4) out c8 $(pbo 8) in c4 $(pbi 4) in c8 $(pbi 8)"
  if [ $cfg = fc-vmem ]; then fcapi F PATCH /hotplug/memory '{"requested_size_mib":2048}'; sleep 2; echo "$cfg plugged 2 GiB: out c8 $(pbo 8) in c8 $(pbi 8)"; fi
  if [ $cfg = ch-vmem ]; then $B/ch-remote --api-socket /tmp/A.sock resize --memory 3G; sleep 2; echo "$cfg plugged 2 GiB: out c8 $(pbo 8) in c8 $(pbi 8)"; fi
  pgstop; if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi
done
echo ALLDONE
