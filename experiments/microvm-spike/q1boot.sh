#!/bin/bash
# Q1(a): N boots per hypervisor, 2 vCPU, 1 GiB, existing PGDATA. Prints: hv run boot_to_ready init_uptime pgstart_uptime
source /work/lib.sh; N=${N:-5}
for n in A F; do cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4; done
for hv in ch fc; do for r in $(seq $N); do
  if [ $hv = ch ]; then n=A; t0=$(now); ch_start hA A 1G 2; else n=F; t0=$(now); fc_start hA F 1024 2; fi
  t=$(wait_pg $t0); sleep 0.3
  i=$(grep -a MVM-INIT /work/ser$n.log | awk '{print $2}'); p=$(grep -a MVM-PG-STARTED /work/ser$n.log | awk '{print $2}')
  echo "$hv $r $t $i $p"
  pgstop; if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi; sleep 0.5
done; done
