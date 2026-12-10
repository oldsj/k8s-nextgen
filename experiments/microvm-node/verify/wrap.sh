#!/bin/bash
# wrap.sh: what dm-thin does when the pool's time counter passes 24 bits, which the note lists as not looked at.
# Every snapshot adds one to the counter, and each mapping stores 24 bits of it. A small pool is made with dmsetup
# from metadata whose counter is set just below 2^24 with thin_restore; then snapshots and writes cross the line.
# After every step each snapshot must still read as it did when taken, and the origin as a shadow file says.
#
#   MICROVM_SSH=<ssh target> verify/wrap.sh [START]      default 16777213 (2^24 - 3)
set -uo pipefail
if [ "${1:-}" != --on-machine ]; then
  : "${MICROVM_SSH:?set MICROVM_SSH to the ssh target of the test machine}"
  here=$(cd "$(dirname "$0")" && pwd)
  ssh "$MICROVM_SSH" 'mkdir -p /var/tmp/microvm-node/verify' && scp -q "$here"/*.sh "$MICROVM_SSH":/var/tmp/microvm-node/verify/ || exit 1
  exec ssh "$MICROVM_SSH" "sudo bash /var/tmp/microvm-node/verify/wrap.sh --on-machine $*"
fi
shift
VG=mvn; T0=${1:-16777213}; X=/var/tmp/microvm-node/verify/wrap; mkdir -p $X; export LVM_SUPPRESS_FD_WARNINGS=1; BAD=0
down() { for d in $(dmsetup ls | awk '/^w[0-9]+\t/{print $1}'); do dmsetup remove $d; done; dmsetup remove wpool 2>/dev/null; }
up() { dmsetup create wpool --table "0 $(blockdev --getsz /dev/$VG/wdata) thin-pool /dev/$VG/wmeta /dev/$VG/wdata 128 0"
  for i in $DEVS; do dmsetup create w$i --table "0 32768 thin /dev/mapper/wpool $i"; done; }
down; lvremove -q -f $VG/wmeta $VG/wdata >/dev/null 2>&1
lvcreate -q -L 32M -n wmeta $VG >/dev/null; lvcreate -q -L 128M -n wdata $VG >/dev/null
printf '<superblock uuid="" time="%s" transaction="1" flags="0" version="2" data_block_size="128" nr_data_blocks="2048">\n  <device dev_id="0" mapped_blocks="0" transaction="0" creation_time="%s" snap_time="%s">\n  </device>\n</superblock>\n' $T0 $T0 $T0 > $X/meta.xml
thin_restore -i $X/meta.xml -o /dev/$VG/wmeta >/dev/null || exit 1
DEVS=0; up; truncate -s 16M $X/shadow; declare -A WANT
csum() { dd if=$1 bs=1M iflag=direct status=none | sha256sum | cut -c1-12; }
dump() { dmsetup message wpool 0 release_metadata_snap 2>/dev/null; dmsetup message wpool 0 reserve_metadata_snap
  thin_dump -m /dev/$VG/wmeta | grep -E '<(superblock|device|single|range)' | sed -E 's/ (uuid|transaction|flags|version|data_block_size|nr_data_blocks|mapped_blocks)="[^"]*"//g; s/^ */    /'
  dmsetup message wpool 0 release_metadata_snap; }
wr() { head -c 4096 /dev/urandom > $X/blk; dd if=$X/blk of=/dev/mapper/w0 bs=4k seek=$(($1*16)) oflag=direct conv=nocreat status=none
  dd if=$X/blk of=$X/shadow bs=4k seek=$(($1*16)) conv=notrunc status=none; echo "write w0 chunk $1"; verify; }
snap() { local n=$1; dmsetup suspend w0; dmsetup message wpool 0 "create_snap $n 0"; dmsetup resume w0
  dmsetup create w$n --table "0 32768 thin /dev/mapper/wpool $n"; DEVS="$DEVS $n"; WANT[$n]=$(csum /dev/mapper/w$n); echo "snapshot w$n of w0"; verify; }
verify() { local i ok="" c; c=$(csum /dev/mapper/w0); [ $c = "$(sha256sum < $X/shadow | cut -c1-12)" ] && ok="w0 ok" || { ok="w0 READS WRONG"; BAD=$((BAD+1)); }
  for i in ${DEVS#0}; do [ "$(csum /dev/mapper/w$i)" = ${WANT[$i]} ] && ok="$ok, w$i ok" || { ok="$ok, w$i CHANGED"; BAD=$((BAD+1)); }; done; echo "  $ok"; }
echo "pool time starts at $T0 (2^24 = 16777216)"
for c in 0 1 2 3; do wr $c; done
snap 1; wr 0; snap 2; wr 1; snap 3; wr 2; wr 2; snap 4; wr 3; wr 0; snap 5; wr 1; wr 2
# The case the identity rests on: a snapshot nobody writes, read as mvn.sh reads it, before and after one write to its origin.
mapof() { dmsetup message wpool 0 release_metadata_snap 2>/dev/null; dmsetup message wpool 0 reserve_metadata_snap
  thin_dump -m --dev-id $1 /dev/$VG/wmeta | grep -E '<(single|range)_mapping' | tr -d ' \t' | sha256sum | cut -c1-12; dmsetup message wpool 0 release_metadata_snap; }
wr 3; snap 6; M6=$(mapof 6); wr 0
echo "snapshot w6, never written: block map $M6 when taken and $(mapof 6) now; content ${WANT[6]} when taken and $(csum /dev/mapper/w6) now"
echo "block maps now:"; dump
echo "pool reloaded:"; down; up; verify
dmesg | grep -iE 'thin|device-mapper' | tail -4 | sed 's/^/  kernel: /'
echo "$BAD wrong reads"
down; lvremove -q -f $VG/wmeta $VG/wdata >/dev/null; rm -rf $X
