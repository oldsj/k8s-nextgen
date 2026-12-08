#!/usr/bin/env python3
"""vconf.py [--rw-fence] [--qmr N] [--noq io-error] [--rn-fencing POLICY] [--down-other rw|rn]
Writes /etc/drbd.d/rw.res (all three VMs) and rn.res (VMs 1-2) like ../mkconf.sh, but fence-peer handlers call the
verifier's controller (v-ask, port 8766). Runs `drbdadm adjust` for the resource that is up."""
import argparse, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from vlib import IP, vm, par
a = argparse.ArgumentParser(); a.add_argument("--rw-fence", action="store_true"); a.add_argument("--qmr")
a.add_argument("--noq", default="suspend-io"); a.add_argument("--rn-fencing", default="resource-and-stonith")
a.add_argument("--rw-dual", action="store_true"); o = a.parse_args()
NET = "protocol C; rr-conflict retry-connect; verify-alg crc32c; ping-int 3; ping-timeout 10; timeout 20; connect-int 3;"
H = 'handlers { fence-peer "/usr/local/sbin/v-ask"; unfence-peer "/bin/true"; }'
rw = f"""resource rw {{
  options {{ quorum majority; on-no-quorum {o.noq}; on-no-data-accessible {o.noq};
            on-suspended-primary-outdated force-secondary; auto-promote no; {f'quorum-minimum-redundancy {o.qmr};' if o.qmr else ''} }}
  net {{ {NET} {'fencing resource-and-stonith;' if o.rw_fence else ''} {'allow-two-primaries yes;' if o.rw_dual else ''} }}
  {H if o.rw_fence else ''}
  device /dev/drbd0; meta-disk internal;
  on lima-nextgen-drbd-1 {{ node-id 0; address {IP[1]}:7789; disk /dev/vg0/vw; }}
  on lima-nextgen-drbd-2 {{ node-id 1; address {IP[2]}:7789; disk /dev/vg0/vw; }}
  on lima-nextgen-drbd-3 {{ node-id 2; address {IP[3]}:7789; disk none; }}
  connection-mesh {{ hosts lima-nextgen-drbd-1 lima-nextgen-drbd-2 lima-nextgen-drbd-3; }}
}}
"""
rn = f"""resource rn {{
  options {{ quorum off; auto-promote no; }}
  net {{ {NET} fencing {o.rn_fencing}; }}
  {H}
  device /dev/drbd1; meta-disk internal;
  on lima-nextgen-drbd-1 {{ node-id 0; address {IP[1]}:7790; disk /dev/vg0/vn; }}
  on lima-nextgen-drbd-2 {{ node-id 1; address {IP[2]}:7790; disk /dev/vg0/vn; }}
}}
"""
def put(n):
    vm(n, f"cat > /etc/drbd.d/rw.res <<'X'\n{rw}X\n" + (f"cat > /etc/drbd.d/rn.res <<'X'\n{rn}X\n" if n != 3 else "") +
       "for r in rw rn; do drbdsetup status $r >/dev/null 2>&1 && drbdadm adjust $r; done; drbdadm dump all >/dev/null && echo ok")
print(par([lambda n=n: put(n) for n in (1, 2, 3)]))
