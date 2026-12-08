#!/bin/bash
# Verifier setup inside mvm-verify (5 GiB emptyDir): tools, binaries, kernel, image, network. No pgbench init.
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
cd /work/img; mv data.ext4 data.gold
for n in A F B; do ln -sf rootfs.ext4 $n-root.ext4; done
du -sh /work; df -h /work | tail -1
