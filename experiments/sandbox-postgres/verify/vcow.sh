#!/bin/bash
# vcow.sh <chunk_sectors> <loop_dio on|off> : (Lima VM, root) copy-on-write write penalty on dm-thin after a snapshot.
# fio straight on the raw thin device (no filesystem), 4 KiB random O_DIRECT writes, IOPS logged every 250 ms.
# The loop devices under the pool use --direct-io=<loop_dio>; with "off" (the author's setup) the loop driver
# writes into the VM's page cache, so even O_DIRECT writes from fio never wait for the disk.
set -u; CH=$1; LD=$2; cd /work
modprobe dm-thin-pool
dmsetup ls | grep -q vpool && { echo "vpool still active"; exit 1; }
mkdir -p /work/thin /work/vlog; rm -f /work/thin/vdata /work/thin/vmeta /work/vlog/*
truncate -s 3G /work/thin/vdata; truncate -s 64M /work/thin/vmeta
DATA=$(losetup -f --show --direct-io=$LD /work/thin/vdata); META=$(losetup -f --show /work/thin/vmeta)
dd if=/dev/zero of=$META bs=4096 count=1 status=none
dmsetup create vpool --table "0 $((3*1024*1024*2)) thin-pool $META $DATA $CH 0"
dmsetup message /dev/mapper/vpool 0 "create_thin 0"
dmsetup create vt --table "0 $((2*1024*1024*2)) thin /dev/mapper/vpool 0"
echo "chunk=$((CH/2))KiB loop_direct_io=$LD $(losetup -l -O NAME,DIO $DATA | tail -1)"
D=/dev/mapper/vt
# f <name> <offset> <size> <secs> <qd> : 4k random direct writes; prints total IOPS and the 250 ms series
f() { fio --name=$1 --filename=$D --offset=$2 --size=$3 --rw=randwrite --bs=4k --direct=1 --ioengine=libaio --iodepth=$5 \
      --runtime=$4 --time_based --write_iops_log=/work/vlog/$1 --log_avg_msec=250 --output-format=json 2>/dev/null \
      | jq -r '"\(.jobs[0].write.iops|floor) iops, clat mean \(.jobs[0].write.clat_ns.mean/1000|floor) us, p99 \(.jobs[0].write.clat_ns.percentile["99.000000"]/1000|floor) us"'
      echo "   series: $(awk -F, '{printf "%d ", $2}' /work/vlog/$1_iops.1.log | cut -c1-400)"; }
snap() { dmsetup suspend vt; dmsetup message /dev/mapper/vpool 0 "create_snap $1 0"; dmsetup resume vt; }
dc() { sync; echo 3 > /proc/sys/vm/drop_caches; }
# provision 0-512M sequentially, then measure first-touch random writes into an unprovisioned region 1G-1.5G
fio --name=prov --filename=$D --offset=0 --size=512M --rw=write --bs=1M --direct=1 >/dev/null 2>&1; dc
echo "first write to unprovisioned blocks (1G-1.5G), qd16 10s: $(f fresh 1G 512M 10 16)"; dc
echo "overwrite of provisioned blocks, qd16 15s (baseline):    $(f base 0 512M 15 16)"; dc
snap 1
echo "overwrite right after snapshot 1, qd16 15s:             $(f after 0 512M 15 16)"; dc
echo "overwrite, snapshot 1 long done, qd16 10s (recovered):  $(f again 0 512M 10 16)"; dc
echo "overwrite baseline qd1 10s:                              $(f base1 0 512M 10 1)"; dc
snap 2
echo "overwrite right after snapshot 2, qd1 20s:              $(f after1 0 512M 20 1)"
echo "pool: $(dmsetup status vpool)  disk free: $(df -h / | tail -1 | awk '{print $4}')"
sync; udevadm settle; for i in 1 2 3 4 5; do dmsetup remove vt 2>/dev/null && break; sleep 1; done; for i in 1 2 3 4 5; do dmsetup remove vpool 2>/dev/null && break; sleep 1; done; losetup -d $DATA $META; rm -f /work/thin/vdata /work/thin/vmeta
