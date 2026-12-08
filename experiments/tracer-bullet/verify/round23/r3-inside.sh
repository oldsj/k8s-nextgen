#!/usr/bin/env bash
# The instance's IPv6 address lives in gVisor's netstack, not the netns; memory at 16 MiB.
set -uo pipefail
export TB_PORT=${TB_PORT:-7495}
. "$(dirname "$0")/lib.sh"
WL=$(cd "$(dirname "$0")" && pwd)/wl
trap 'cleanup_all; real_stop >/dev/null 2>&1' EXIT
fresh; start_server; real_stop >/dev/null 2>&1; real_agent start | tail -1
"$TB" apply -f $WL/lowmem.json --request-id l1 | tail -1
ID=$(q "select id from objects where kind='instance'")
"$TB" view workload lowmem | grep -E 'observed|address'
invm "R='runsc --root /run/tb-runsc'; C=tb-$ID-g1
  echo 'addresses inside the sandbox (/proc/net/if_inet6 and ip addr via runsc exec):'; \$R exec \$C cat /proc/net/if_inet6; \$R exec \$C ip addr 2>&1 | grep -E 'inet|eth' 
  echo 'listeners inside the sandbox:'; \$R exec \$C netstat -ltn 2>&1 | head -5
  echo 'netns of the sandbox process vs the tb netns:'; readlink /proc/\$(\$R list | awk -v c=\$C '\$1==c{print \$2}')/ns/net; ip netns identify \$(\$R list | awk -v c=\$C '\$1==c{print \$2}')
  echo 'interfaces in the netns (the veth has no address on the host side of gVisor):'; ip -n \$C -o link | awk '{print \$2, \$3}'
  echo 'cgroup:'; for f in memory.max memory.peak memory.current memory.events; do echo \"\$f: \$(cat /sys/fs/cgroup/tb/\$C/\$f | tr '\n' ' ')\"; done
  echo 'connections from the agent (host netns) to the instance, sampled for 3 s:'; for i in 1 2 3; do ss -tn state all dst [\$(\$R exec \$C cat /proc/net/if_inet6 | awk '\$6!=\"lo\"{print \$1}' | head -1 | sed 's/..../&:/g; s/:\$//')] 2>/dev/null | tail -n +2; sleep 1; done | sort | uniq -c | head"
sleep 3; "$TB" view workload lowmem | grep -E 'observed|now'
