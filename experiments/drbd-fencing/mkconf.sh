#!/usr/bin/env bash
# Writes /etc/drbd.d/rw.res (VMs 1-3) and rn.res (VMs 1-2), plus the in-VM helper scripts.
# Usage: mkconf.sh [rn-fencing-policy]   (default resource-and-stonith; N-c2 uses dont-care)
source "$(dirname "$0")/lib.sh"
FP=${1:-resource-and-stonith}
NOQ=${NOQ:-suspend-io}
for n in 1 2 3; do eval IP$n=$(vmip $n); done
NET='protocol C; rr-conflict retry-connect; verify-alg crc32c; ping-int 3; ping-timeout 10; timeout 20; connect-int 3;'
cat > "$STATE/rw.res" <<R
resource rw {
  options { quorum majority; on-no-quorum $NOQ; on-no-data-accessible $NOQ;
            on-suspended-primary-outdated force-secondary; auto-promote no; ${QMR:+quorum-minimum-redundancy $QMR;} }
  net { $NET ${FENCE_RW:+fencing resource-and-stonith;} }
  ${FENCE_RW:+handlers { fence-peer "/usr/local/sbin/ask-controller"; unfence-peer "/bin/true"; \}}
  device /dev/drbd0; meta-disk internal;
  on lima-nextgen-drbd-1 { node-id 0; address $IP1:7789; disk /dev/vg0/vw; }
  on lima-nextgen-drbd-2 { node-id 1; address $IP2:7789; disk /dev/vg0/vw; }
  on lima-nextgen-drbd-3 { node-id 2; address $IP3:7789; disk none; }
  connection-mesh { hosts lima-nextgen-drbd-1 lima-nextgen-drbd-2 lima-nextgen-drbd-3; }
}
R
cat > "$STATE/rn.res" <<R
resource rn {
  options { quorum off; auto-promote no; }
  net { $NET fencing $FP; }
  handlers { fence-peer "/usr/local/sbin/ask-controller"; unfence-peer "/bin/true"; }
  device /dev/drbd1; meta-disk internal;
  on lima-nextgen-drbd-1 { node-id 0; address $IP1:7790; disk /dev/vg0/vn; }
  on lima-nextgen-drbd-2 { node-id 1; address $IP2:7790; disk /dev/vg0/vn; }
}
R
for n in 1 2 3; do
  vm $n "sed -i 's/usage-count yes/usage-count no/' /etc/drbd.d/global_common.conf"
  limactl shell nextgen-drbd-$n sudo tee /etc/drbd.d/rw.res < "$STATE/rw.res" >/dev/null
  [ $n != 3 ] && limactl shell nextgen-drbd-$n sudo tee /etc/drbd.d/rn.res < "$STATE/rn.res" >/dev/null
  for f in writer.sh ask-controller readblocks.py; do
    limactl shell nextgen-drbd-$n sudo tee /usr/local/sbin/$f < "$D/vm/$f" >/dev/null
  done
  vm $n 'chmod +x /usr/local/sbin/*; drbdadm -c /etc/drbd.conf dump all >/dev/null && echo conf-ok-$(hostname)'
done
