#!/bin/bash
for r in rs rs-ns rs-kvm; do echo "== $r"; /work/gv/runsc --root=/work/$r list 2>&1; done
ip netns list; ip -br addr | head -20; df -h /work; du -sh /work/img /work/pg 2>/dev/null
ls /work/gv; /work/gv/runsc --version | head -2
pod=$(cat /proc/self/cgroup | cut -d: -f3 | xargs dirname); echo "pod cgroup $pod"; cat /sys/fs/cgroup$pod/cpu.max; grep -E 'nr_|throttled' /sys/fs/cgroup$pod/cpu.stat
cg=$(cut -d: -f3 /proc/self/cgroup); cat /sys/fs/cgroup$cg/cpu.max
which tcpdump pg_amcheck jq nstat
