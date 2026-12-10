#!/bin/bash
# Run on the test machine as root, once. Installs tools, downloads the pinned hypervisor and guest kernel, builds the
# guest image, and makes the volume group and the thin pool. Everything lands under /var/lib/mvn and in volume group
# "mvn" on $MVN_DISK (default /dev/sdb). Nothing is written to the repository.
set -euo pipefail
W=/var/lib/mvn; DISK=${MVN_DISK:-/dev/sdb}
CHV=v55.0
CH_SHA=${CH_SHA:-}          # set to refuse another binary; the checksums are printed at the end either way
KURL=https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/20261202-5d68cf7f7993-0/x86_64/vmlinux-6.18.62
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq lvm2 thin-provisioning-tools mmdebstrap jq socat bc curl e2fsprogs fsverity postgresql-16 >/dev/null
tune2fs -O verity "$(findmnt -no SOURCE --target /var/lib)" >/dev/null      # for the sealed-image run (ext4)
systemctl disable --now postgresql >/dev/null 2>&1 || true      # only psql and pgbench are wanted on the machine
mkdir -p $W/bin $W/img $W/inst $W/ckpt $W/id
cd $W/bin
[ -x cloud-hypervisor ] || {
  curl -sSfL -o cloud-hypervisor https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/$CHV/cloud-hypervisor-static
  curl -sSfL -o ch-remote https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/$CHV/ch-remote-static
  chmod +x cloud-hypervisor ch-remote; }
[ -z "$CH_SHA" ] || echo "$CH_SHA  cloud-hypervisor" | sha256sum -c -
[ -s $W/img/vmlinux ] || curl -sSfL -o $W/img/vmlinux $KURL

# Guest image: Ubuntu 24.04 minbase plus Postgres 16, PID 1 is /sbin/mvm-init. The root disk is read-only and shared by
# every guest, so it needs no snapshot; its file is named by its SHA-256 and the manifest records that.
if ! ls $W/img/rootfs-*.ext4 >/dev/null 2>&1; then
  rm -rf $W/img/root
  mmdebstrap --variant=minbase --components=main,universe \
    --include=postgresql-16,iproute2,socat,procps,util-linux noble $W/img/root >/dev/null 2>&1
  mkdir -p $W/img/root/pg
  cat > $W/img/root/sbin/mvm-init <<'INIT'
#!/bin/bash
# PID 1 of the guest. Root is read-only; everything that changes is on tmpfs or on the volume (/dev/vdb, mounted /pg).
export PATH=/usr/lib/postgresql/16/bin:/usr/sbin:/usr/bin:/sbin:/bin
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev 2>/dev/null
mkdir -p /dev/pts /dev/shm; mount -t devpts devpts /dev/pts; mount -t tmpfs tmpfs /dev/shm
mount -t tmpfs tmpfs /run; mount -t tmpfs tmpfs /tmp; chmod 1777 /tmp
echo "MVM-INIT $(cat /proc/uptime)"
ip link set lo up; ip addr add 10.78.0.2/24 dev eth0; ip link set eth0 up
socat TCP-LISTEN:7000,reuseaddr,fork EXEC:/bin/bash,stderr &     # root command agent, reachable only from the guest's own namespace
mount -o noatime /dev/vdb /pg && mkdir -p /pg/data /run/postgresql && chown postgres:postgres /pg/data /run/postgresql && chmod 700 /pg/data
if [ ! -s /pg/data/PG_VERSION ]; then
  su postgres -c "/usr/lib/postgresql/16/bin/initdb -D /pg/data --auth=trust >/dev/null"; echo "host all all 0.0.0.0/0 trust" >> /pg/data/pg_hba.conf
fi
su postgres -c "/usr/lib/postgresql/16/bin/postgres -D /pg/data -c listen_addresses=* -c shared_buffers=256MB -c max_connections=50 >/tmp/pg.log 2>&1 &"
echo "MVM-PG-STARTED $(cat /proc/uptime)"
while true; do sleep 3600; done
INIT
  chmod +x $W/img/root/sbin/mvm-init
  truncate -s 1500M $W/img/rootfs.tmp; mkfs.ext4 -q -F -d $W/img/root $W/img/rootfs.tmp
  h=$(sha256sum $W/img/rootfs.tmp | cut -d' ' -f1); mv $W/img/rootfs.tmp $W/img/rootfs-$h.ext4; chmod 0444 $W/img/rootfs-$h.ext4
  rm -rf $W/img/root
fi

# Volume group and thin pool with 64 KiB chunks (ADR 0019's "small chunks"). Nothing else is put on the disk.
vgs mvn >/dev/null 2>&1 || { pvcreate -q $DISK; vgcreate -q mvn $DISK; }
lvs mvn/pool >/dev/null 2>&1 || lvcreate -q -L 30G -c 64k -T mvn/pool
echo "cloud-hypervisor $($W/bin/cloud-hypervisor --version) sha256 $(sha256sum $W/bin/cloud-hypervisor | cut -d' ' -f1)"
echo "ch-remote sha256 $(sha256sum $W/bin/ch-remote | cut -d' ' -f1)"
echo "vmlinux sha256 $(sha256sum $W/img/vmlinux | cut -d' ' -f1)"
ls -l $W/img; lvs mvn; thin_dump --version; psql --version
