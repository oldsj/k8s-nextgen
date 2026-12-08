#!/bin/bash
# cow.sh <chunk_sectors> : (Lima VM, root) pgbench read-write on a dm-thin volume before a snapshot,
# on the origin right after it, and on a branch right after a second snapshot. pgbench -P 5 shows how long
# the copy-on-write penalty lasts. Postgres runs directly in the VM (no gVisor), to isolate the block layer.
set -u; CH=$1; SB=${2:-128MB}; cd /work
PG=/usr/lib/postgresql/17/bin; export PGUSER=postgres PATH=$PG:$PATH
asu() { setpriv --reuid=999 --regid=999 --clear-groups "$@"; }
modprobe dm-thin-pool; getent passwd 999 >/dev/null || useradd -r -u 999 -M -s /usr/sbin/nologin pg999
# run on a freshly booted VM: refuse if a cow pool is still active
dmsetup ls | grep -q cpool && { echo "cpool still active: restart the VM first"; exit 1; }
mkdir -p /work/thin /cow/o /cow/b
rm -f /work/thin/cdata /work/thin/cmeta; truncate -s 3G /work/thin/cdata; truncate -s 64M /work/thin/cmeta
DATA=$(losetup -f --show /work/thin/cdata); META=$(losetup -f --show /work/thin/cmeta)
dd if=/dev/zero of=$META bs=4096 count=1 status=none
dmsetup create cpool --table "0 $((3*1024*1024*2)) thin-pool $META $DATA $CH 0"
dmsetup message /dev/mapper/cpool 0 "create_thin 0"
dmsetup create co --table "0 $((2*1024*1024*2)) thin /dev/mapper/cpool 0"
mkfs.ext4 -q /dev/mapper/co; mount /dev/mapper/co /cow/o
mkdir -p /cow/o/pg; chown 999:999 /cow/o/pg; chmod 700 /cow/o/pg
asu $PG/initdb -D /cow/o/pg --auth=trust -U postgres >/dev/null
O="-p 5440 -c shared_buffers=$SB -c unix_socket_directories=/tmp -c checkpoint_timeout=30s"
asu $PG/pg_ctl -D /cow/o/pg -o "$O" -l /work/logs/cow-o.log -w start >/dev/null
pgbench -h /tmp -p 5440 -i -s 10 -q postgres >/dev/null 2>&1; psql -h /tmp -p 5440 -qc 'vacuum analyze' -c checkpoint
run() { pgbench -h /tmp -p $1 -n -c 4 -j 2 -T $2 -P 5 postgres 2>&1 | grep -oP '^progress: \K[0-9.]+ s, [0-9.]+ tps' | awk '{printf "%s:%s ", $1, $3}'; echo; }
echo "chunk=$((CH/2))KiB shared_buffers=$SB checkpoint_timeout=30s"
# raw block-layer check: 4 KiB random direct writes to a 512 MiB file, 20 s, before and after a snapshot
command -v fio >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq fio >/dev/null 2>&1
fio --name=w --filename=/cow/o/fio.dat --size=512M --rw=write --bs=1M --direct=1 >/dev/null 2>&1
fr() { fio --name=r --filename=/cow/o/fio.dat --size=512M --rw=randwrite --bs=4k --direct=1 --ioengine=libaio --iodepth=16 --runtime=$1 --time_based --output-format=json 2>/dev/null | jq -r '.jobs[0].write.iops|floor'; }
echo "fio 4k randwrite iops before snapshot: $(fr 20)"
dmsetup suspend co; dmsetup message /dev/mapper/cpool 0 "create_snap 9 0"; dmsetup resume co
echo "fio 4k randwrite iops after snapshot, 5 s windows: $(for i in 1 2 3 4 5 6; do echo -n "$(fr 5) "; done)"
rm -f /cow/o/fio.dat; dmsetup message /dev/mapper/cpool 0 "delete 9"
echo "origin before snapshot (60 s, tps per 5 s): $(run 5440 60)"
psql -h /tmp -p 5440 -qc checkpoint
dmsetup suspend co; dmsetup message /dev/mapper/cpool 0 "create_snap 1 0"; dmsetup resume co
echo "origin after snapshot 1 (90 s): $(run 5440 90)"
psql -h /tmp -p 5440 -qc checkpoint
dmsetup suspend co; dmsetup message /dev/mapper/cpool 0 "create_snap 2 0"; dmsetup resume co
asu $PG/pg_ctl -D /cow/o/pg -m fast -w stop >/dev/null   # origin idle while the branch is measured
dmsetup create cb --table "0 $((2*1024*1024*2)) thin /dev/mapper/cpool 2"; mount /dev/mapper/cb /cow/b
asu $PG/pg_ctl -D /cow/b/pg -o "${O/5440/5441}" -l /work/logs/cow-b.log -w start >/dev/null
echo "branch after snapshot 2 (90 s): $(run 5441 90)"
echo "pool: $(dmsetup status cpool)  vm_disk_free: $(df -h / | tail -1 | awk "{print \$4}")"
asu $PG/pg_ctl -D /cow/b/pg -m fast -w stop >/dev/null; umount /cow/o 2>/dev/null
# teardown, so the next run starts clean and the VM's disk is returned
sync; umount /cow/o /cow/b 2>/dev/null; dmsetup remove cb; dmsetup remove co; dmsetup remove cpool
losetup -d $DATA $META; rm -f /work/thin/cdata /work/thin/cmeta
