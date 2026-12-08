#!/usr/bin/env bash
# setup.sh : creates VMs 2-3 like VM 1 (see PLAN.md), installs DRBD, builds pools, writes configs, brings up rw and rn.
# Idempotent enough for a rerun on existing VMs: skips steps already done.
source "$(dirname "$0")/lib.sh"
for n in 1 2 3; do
  limactl list -q | grep -qx nextgen-drbd-$n || limactl create --tty=false --name=nextgen-drbd-$n --cpus=2 --memory=2 --disk=8 \
    --mount-none --containerd=none --network=lima:user-v2 template:ubuntu-24.04
  limactl list nextgen-drbd-$n | grep -q Running || limactl start --tty=false nextgen-drbd-$n
  vm $n 'test -e /proc/drbd' || vm $n 'DEBIAN_FRONTEND=noninteractive add-apt-repository -y ppa:linbit/linbit-drbd9-stack && apt-get update -q &&
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q linux-headers-$(uname -r) drbd-dkms drbd-utils lvm2 thin-provisioning-tools &&
    modprobe drbd && systemctl disable --now unattended-upgrades'
done
for n in 1 2; do  # thin pool with 64 KiB chunks on a loop file; re-activate after a VM restart
  vm $n 'if [ ! -e /var/tmp/pool.img ]; then truncate -s 1G /var/tmp/pool.img && L=$(losetup -f --show /var/tmp/pool.img) && pvcreate -q $L && vgcreate -q vg0 $L &&
    lvcreate -q -L 900M --chunksize 64k -T vg0/pool && lvcreate -q -V 256M -T vg0/pool -n vw && lvcreate -q -V 256M -T vg0/pool -n vn;
    else losetup -j /var/tmp/pool.img | grep -q loop || losetup -f /var/tmp/pool.img; vgchange -ay vg0 >/dev/null; fi'
done
"$D/mkconf.sh"
"$D/net.sh" init
for n in 1 2 3; do vm $n 'modprobe drbd; drbdadm status rw >/dev/null 2>&1 || { [ $(hostname) != lima-nextgen-drbd-3 ] && { drbdadm dump-md rw >/dev/null 2>&1 || drbdadm create-md --force rw; }; drbdadm up rw; }'; done
for n in 1 2; do vm $n 'drbdadm status rn >/dev/null 2>&1 || { drbdadm dump-md rn >/dev/null 2>&1 || drbdadm create-md --force rn; drbdadm up rn; }'; done
