#!/bin/bash
# Source inside mvm-node. Helpers for the microvm spike.
B=/work/bin; I=/work/img
CMDLINE="console=ttyS0 reboot=k panic=1 root=/dev/vda rw init=/sbin/mvm-init mvm_ip=10.78.0.2 memhp_default_state=online"
export PGCONNECT_TIMEOUT=2 PGDATABASE=postgres PGUSER=postgres
now() { date +%s.%N; }
el() { echo "$(now) - $1" | bc -l | xargs printf '%.3f'; }   # seconds since $1
# fresh disk copies for guest NAME
mkdisks() { cp --sparse=always $I/rootfs.ext4 $I/$1-root.ext4; cp --sparse=always $I/data.gold $I/$1-data.ext4; }
# wait until Postgres in the guest answers pg_isready; prints seconds since $1; timeout $2 (default 60)
wait_pg() { local t0=$1 lim=${2:-60}; while ! timeout 0.2 pg_isready -q -h 10.78.0.2 2>/dev/null; do sleep 0.01; [ "$(el $t0 | cut -d. -f1)" -ge $lim ] && { echo TIMEOUT; return 1; }; done; el $t0; }
wait_q() { local t0=$1; until timeout 0.3 psql -qAt -h 10.78.0.2 -U postgres -c 'select 1' >/dev/null 2>&1; do sleep 0.01; [ "$(el $t0 | cut -d. -f1)" -ge 60 ] && { echo TIMEOUT; return 1; }; done; el $t0; }
agent() { echo "$1" | socat -t 30 - TCP:10.78.0.2:7000; }
# ch_start NS NAME MEM(e.g. 1G) CPUS [extra args...]  (api socket /tmp/NAME.sock, serial /work/serNAME.log, events /work/evNAME.log)
ch_start() { local ns=$1 n=$2 m=$3 c=$4; shift 4; rm -f /tmp/$n.sock /work/ev$n.log /work/ser$n.log
  ip netns exec $ns $B/cloud-hypervisor --api-socket /tmp/$n.sock --event-monitor path=/work/ev$n.log \
    --kernel $I/vmlinux-6.18.62 --cmdline "$CMDLINE" --cpus boot=$c --memory size=$m \
    --disk path=$I/$n-root.ext4,image_type=raw${DISKOPT} path=$I/$n-data.ext4,image_type=raw${DISKOPT} \
    --net tap=tap0,mac=06:00:0a:4e:00:02 --serial file=/work/ser$n.log --console off "$@" >/work/ch$n.out 2>&1 &
  echo $! > /work/$n.pid; }
ch_stop() { local n=$1; $B/ch-remote --api-socket /tmp/$n.sock shutdown-vmm >/dev/null 2>&1; sleep 0.5; kill $(cat /work/$n.pid 2>/dev/null) 2>/dev/null; pkill -f "api-socket /tmp/$n.sock" ; sleep 0.3; true; }
# fc_start NS NAME MEMMIB CPUS [extra-json-for-top-level]  (api /tmp/NAME.sock, serial /work/serNAME.log)
fc_cfg() { local n=$1 m=$2 c=$3 extra=$4; cat > /work/$n.json <<J
{"boot-source":{"kernel_image_path":"$I/vmlinux-6.18.62","boot_args":"${CMDLINE/root=\/dev\/vda rw /}"},
 "drives":[{"drive_id":"rootfs","path_on_host":"$I/$n-root.ext4","is_root_device":true,"is_read_only":false,"cache_type":"${FCCACHE:-Writeback}"},
           {"drive_id":"data","path_on_host":"$I/$n-data.ext4","is_root_device":false,"is_read_only":false,"cache_type":"${FCCACHE:-Writeback}"}],
 "machine-config":{"vcpu_count":$c,"mem_size_mib":$m},
 "network-interfaces":[{"iface_id":"eth0","guest_mac":"06:00:0a:4e:00:02","host_dev_name":"tap0"}]$extra}
J
}
fc_start() { local ns=$1 n=$2 m=$3 c=$4 extra=$5; rm -f /tmp/$n.sock; fc_cfg $n $m $c "$extra"
  ip netns exec $ns $B/firecracker --api-sock /tmp/$n.sock --config-file /work/$n.json >/work/ser$n.log 2>&1 &
  echo $! > /work/$n.pid; }
fc_bare() { local ns=$1 n=$2; rm -f /tmp/$n.sock; ip netns exec $ns $B/firecracker --api-sock /tmp/$n.sock >/work/ser$n.log 2>&1 & echo $! > /work/$n.pid; for i in $(seq 200); do [ -S /tmp/$n.sock ] && break; sleep 0.005; done; }
fcapi() { local n=$1 meth=$2 path=$3 body=$4; curl -s --unix-socket /tmp/$n.sock -X $meth "http://localhost$path" -H 'Content-Type: application/json' ${body:+-d "$body"}; }
fc_stop() { local n=$1; kill $(cat /work/$n.pid 2>/dev/null) 2>/dev/null; sleep 0.3; pkill -f "api-sock /tmp/$n.sock"; sleep 0.2; true; }
# the pod-level memory cgroup (guest RAM is charged here; limit 7 GiB)
PODCG=/sys/fs/cgroup$(dirname $(cut -d: -f3 /proc/self/cgroup))
memcur() { echo $(( $(cat $PODCG/memory.current) / 1048576 ))MiB; }
# clean guest stop of Postgres and the data disk (always before killing a VMM whose disk will be reused)
pgstop() { agent 'pkill memload; su postgres -c "/usr/lib/postgresql/17/bin/pg_ctl -D /pg/data stop -m fast" >/dev/null; sync; umount /pg; sync' >/dev/null 2>&1; }
# prepare a guest's disks: fresh copies, first boot (initdb), pgbench scale 30, clean stop
prep() { local hv=$1 n=$2; mkdisks $n; local t0=$(now)
  if [ $hv = ch ]; then ch_start hA $n 1G 2; else fc_start hA $n 1024 2; fi; wait_pg $t0 >/dev/null
  agent 'sync'; pgbench -i -q -s 30 -h 10.78.0.2 -U postgres 2>&1 | tail -1; psql -h 10.78.0.2 -U postgres -c checkpoint >/dev/null
  pgstop; if [ $hv = ch ]; then ch_stop $n; else fc_stop $n; fi; }
# stop before the emptyDir (limit 9 GiB, reflinks counted in full) gets near the limit
duguard() { local g=$(du -sm /work | cut -f1); [ $g -lt 6144 ] && return 0; echo "DUGUARD: /work is ${g} MiB, stopping"; return 1; }
