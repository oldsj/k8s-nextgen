#!/bin/bash
# thinprobe.sh: the facts about dm-thin that the identity rests on, shown on the machine's own kernel, and two costs.
# Run on the test machine as root after setup.sh:  bash thinprobe.sh
#   1. When does a write change a thin device's block map?
#   2. What does a thin snapshot cost when dm-thin is driven directly, without LVM? (a separate small pool)
#   3. What does the block map digest cost on a fragmented volume? (32,768 single mappings)
set -uo pipefail
M="bash $(dirname "$0")/mvn.sh"; VG=mvn; export LVM_SUPPRESS_FD_WARNINGS=1
wr() { dd if=/dev/urandom of=/dev/$VG/$1 bs=4k count=1 seek=$2 oflag=direct status=none; }   # one 4 KiB write at 4 KiB block $2
sum() { $M mapsum $1; }
say() { local was=$1 now=$2; shift 2; echo "$*: block map $([ $was = $now ] && echo UNCHANGED || echo changed)"; }

echo "1. block map changes (64 KiB chunks; 4 KiB direct writes)"
lvcreate -q -V 64M -T $VG/pool -n p-o >/dev/null
for b in 0 100 200 300; do wr p-o $b; done
a=$(sum p-o); wr p-o 0; b=$(sum p-o); say $a $b "  no snapshot exists, a mapped block is overwritten"
lvcreate -q -s -kn $VG/p-o -n p-s >/dev/null
echo "  a new snapshot's block map equals its origin's: $([ "$(sum p-s)" = "$(sum p-o)" ] && echo yes || echo NO)"
a=$(sum p-o); wr p-o 0; b=$(sum p-o); say $a $b "  after the snapshot, first overwrite of a block on the origin"
wr p-o 0; c=$(sum p-o); say $b $c "  second overwrite of that block on the origin"
a=$(sum p-s); wr p-s 100; b=$(sum p-s); say $a $b "  first overwrite of a block on the snapshot"
dd if=/dev/$VG/p-s bs=4k count=1 skip=200 iflag=direct status=none | dd of=/dev/$VG/p-s bs=4k seek=200 oflag=direct status=none
c=$(sum p-s); say $b $c "  the same bytes written back to a block on the snapshot"
wr p-s 5000; d=$(sum p-s); say $c $d "  a write to an unmapped block on the snapshot"
blkdiscard -o 1179648 -l 65536 /dev/$VG/p-s; e=$(sum p-s); say $d $e "  a discard of one mapped chunk on the snapshot"
dd if=/dev/zero of=/dev/$VG/p-s bs=4k count=1 seek=100 status=none; f=$(sum p-s); say $e $f "  a buffered write, not synced by the writer, to a block already rewritten"
dd if=/dev/zero of=/dev/$VG/p-s bs=4k count=1 seek=2000 status=none; g=$(sum p-s); say $f $g "  a buffered write, not synced by the writer, to a new block"
lvremove -q -f $VG/p-s >/dev/null
a=$(sum p-o); wr p-o 200; b=$(sum p-o); say $a $b "  after the snapshot is deleted, first overwrite of an old block on the origin"
lvremove -q -f $VG/p-o >/dev/null

echo "2. a thin snapshot without LVM: suspend, create_snap, resume on a pool made with dmsetup"
lvcreate -q -L 64M -n rawmeta $VG >/dev/null; lvcreate -q -L 1G -n rawdata $VG >/dev/null
dd if=/dev/zero of=/dev/$VG/rawmeta bs=4k count=1 status=none
dmsetup create rawpool --table "0 $(blockdev --getsz /dev/$VG/rawdata) thin-pool /dev/$VG/rawmeta /dev/$VG/rawdata 128 0"
dmsetup message rawpool 0 "create_thin 0"; dmsetup create rawthin --table "0 1048576 thin /dev/mapper/rawpool 0"
dd if=/dev/urandom of=/dev/mapper/rawthin bs=1M count=64 oflag=direct status=none
for i in 1 2 3 4 5; do t0=$(date +%s%N); dmsetup suspend rawthin; dmsetup message rawpool 0 "create_snap $i 0"; dmsetup resume rawthin
  echo "  snapshot $i: $(( ($(date +%s%N) - t0) / 1000 )) microseconds"; done
dmsetup remove rawthin; dmsetup remove rawpool; lvremove -q -f $VG/rawmeta $VG/rawdata >/dev/null

echo "3. block map digest of a fragmented volume"
lvcreate -q -V 8G -T $VG/pool -n p-big >/dev/null
python3 -I -c 'import os
fd=os.open("/dev/mvn/p-big",os.O_WRONLY); b=os.urandom(4096)
for i in range(32768): os.pwrite(fd,b,i*131072)
os.fsync(fd)'
for i in 1 2 3; do t0=$(date +%s%N); sum p-big >/dev/null; echo "  digest $i: $(( ($(date +%s%N) - t0) / 1000000 )) ms"; done
echo "  mapped ranges: $(dmsetup message $VG-pool-tpool 0 reserve_metadata_snap; thin_dump -m --dev-id $(lvs --noheadings -o thin_id $VG/p-big | tr -d ' ') /dev/mapper/$VG-pool_tmeta | grep -cE '<(single|range)_mapping'; dmsetup message $VG-pool-tpool 0 release_metadata_snap)"
lvremove -q -f $VG/p-big >/dev/null

echo "4. 4 KiB random writes on a 1 GiB thin volume, counted each second, with a snapshot taken after second 4"
lvcreate -q -V 1G -T $VG/pool -n p-w >/dev/null; dd if=/dev/urandom of=/dev/$VG/p-w bs=4M count=256 oflag=direct status=none
for mode in direct dsync; do
  python3 -I -c 'import os,sys,mmap,random,time
flags=os.O_WRONLY|os.O_DIRECT|(os.O_DSYNC if sys.argv[1]=="dsync" else 0)
fd=os.open("/dev/mvn/p-w",flags); b=mmap.mmap(-1,4096); b.write(os.urandom(4096)); t0=time.time(); n=[0]*10
while True:
    s=int(time.time()-t0)
    if s>=10: break
    os.pwrite(fd,b,random.randrange(262144)*4096); n[s]+=1
print("  O_DIRECT%s, writes each second: %s" % ("|O_DSYNC" if sys.argv[1]=="dsync" else ""," ".join(map(str,n))))' $mode &
  sleep 4; t0=$(date +%s%N); lvcreate -q -s $VG/p-w -n p-ws-$mode >/dev/null 2>&1
  echo "  (lvcreate took $(( ($(date +%s%N) - t0) / 1000000 )) ms, starting at second 4)"; wait
done
lvremove -q -f $VG/p-ws-direct $VG/p-ws-dsync $VG/p-w >/dev/null
