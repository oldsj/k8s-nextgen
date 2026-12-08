#!/bin/bash
# Run inside mvm-node after the pod starts: tools, binaries, kernel, image, network, prepared data disk.
# Disk budget: the kubelet counts reflinked copies at full size against the 9 GiB emptyDir, so keep one set of guest
# disks (G-*) shared by CH (name A) and FC (name F) through symlinks; they never run at the same time.
set -e
apt-get update -qq && apt-get install -y -qq curl iproute2 e2fsprogs procps jq socat bc strace >/dev/null 2>&1
mkdir -p /work/bin /work/img /work/out; cd /work/bin
curl -sSfL -o cloud-hypervisor https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v55.0/cloud-hypervisor-static
curl -sSfL -o ch-remote https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v55.0/ch-remote-static
curl -sSfL https://github.com/firecracker-microvm/firecracker/releases/download/v1.18.0/firecracker-v1.18.0-x86_64.tgz | tar xz
mv release-v1.18.0-x86_64/firecracker-v1.18.0-x86_64 firecracker; rm -rf release-v1.18.0-x86_64; chmod +x cloud-hypervisor ch-remote firecracker
curl -sSfL -o /work/img/vmlinux-6.18.62 https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/20261202-5d68cf7f7993-0/x86_64/vmlinux-6.18.62
bash /work/mkimg.sh >/dev/null
bash /work/net.sh >/dev/null
cd /work/img
for n in A F; do ln -sf G-root.ext4 $n-root.ext4; ln -sf G-data.ext4 $n-data.ext4; ln -sf rootfs.ext4 $n-root.gold; ln -sf data.gold $n-data.gold; done
set +e; source /work/lib.sh
cp --sparse=always rootfs.ext4 G-root.ext4; cp --sparse=always data.ext4 G-data.ext4
t0=$(now); ch_start hA A 1G 2; wait_pg $t0 >/dev/null; agent sync >/dev/null
pgbench -i -q -s 30 -h 10.78.0.2 2>&1 | tail -1; psql -h 10.78.0.2 -qc checkpoint; pgstop; ch_stop A
cp --reflink=always G-data.ext4 data.gold; rm -f data.ext4
cp --reflink=always rootfs.ext4 G-root.ext4
ls -ls /work/img; du -sh /work
