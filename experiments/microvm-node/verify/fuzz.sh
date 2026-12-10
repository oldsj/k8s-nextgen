#!/bin/bash
# fuzz.sh: random snapshots, writes, rewrites, discards, deletions and pool reloads on small thin volumes, looking for
# one thing: a device whose block map equals a map recorded when a snapshot was taken, with other content.
# That would be "an equal block map, changed content", which the identity says cannot happen.
#
#   MICROVM_SSH=<ssh target> verify/fuzz.sh [STEPS] [SEED]      default 120 steps, seed 1
#
# It uses its own thin pool (mvn/fz, 512 MiB, 64 KiB chunks, as the spike's pool) and removes it at the end.
set -uo pipefail
if [ "${1:-}" != --on-machine ]; then
  : "${MICROVM_SSH:?set MICROVM_SSH to the ssh target of the test machine}"
  here=$(cd "$(dirname "$0")" && pwd)
  ssh "$MICROVM_SSH" 'mkdir -p /var/tmp/microvm-node/verify' && scp -q "$here"/*.sh "$MICROVM_SSH":/var/tmp/microvm-node/verify/ || exit 1
  exec ssh "$MICROVM_SSH" "sudo bash /var/tmp/microvm-node/verify/fuzz.sh --on-machine $*"
fi
shift
VG=mvn; P=fz; STEPS=${1:-120}; RANDOM=${2:-1}; export LVM_SUPPRESS_FD_WARNINGS=1
declare -A TID REC WHERE; DEVS=(); NEXT=0; HIST=""; CHECKS=0; HITS=0
for x in $(lvs --noheadings -o lv_name,pool_lv $VG 2>/dev/null | awk -v p=$P '$2==p{print $1}'); do lvremove -q -f $VG/$x >/dev/null; done      # a killed run's leftovers
lvs $VG/$P >/dev/null 2>&1 || lvcreate -q -L 512M -c 64k -T $VG/$P >/dev/null || exit 1
msum() { blockdev --flushbufs /dev/$VG/$1 2>/dev/null
  dmsetup message $VG-$P-tpool 0 release_metadata_snap 2>/dev/null; dmsetup message $VG-$P-tpool 0 reserve_metadata_snap || { echo "reserve failed"; exit 1; }
  thin_dump -m --dev-id ${TID[$1]} /dev/mapper/$VG-${P}_tmeta | grep -E '<(single|range)_mapping' | tr -d ' \t' | sha256sum | cut -c1-16
  dmsetup message $VG-$P-tpool 0 release_metadata_snap; }
csum() { dd if=/dev/$VG/$1 bs=1M iflag=direct status=none | sha256sum | cut -c1-16; }
pick() { echo ${DEVS[$((RANDOM % ${#DEVS[@]}))]}; }
newdev() { NEW=f$NEXT; NEXT=$((NEXT+1)); }
adopt() { TID[$1]=$(lvs --noheadings -o thin_id $VG/$1 | tr -d ' '); DEVS+=($1); }
drop() { local d=$1 n=(); lvremove -q -f $VG/$d >/dev/null; for x in "${DEVS[@]}"; do [ $x = $d ] || n+=($x); done; DEVS=("${n[@]}"); }
# record: what a manifest would hold for the snapshot just taken
record() { local m c; m=$(msum $1); c=$(csum $1)
  if [ -n "${REC[$m]:-}" ] && [ "${REC[$m]}" != $c ]; then echo "BROKEN at step $i: new snapshot $1 has recorded map $m with content $c, recorded ${REC[$m]} (${WHERE[$m]})"; echo "$HIST"; exit 1; fi
  REC[$m]=$c; WHERE[$m]="$1 at step $i"; }
check() { local d m c; declare -A now=()
  for d in "${DEVS[@]}"; do m=$(msum $d); CHECKS=$((CHECKS+1))
    if [ -n "${REC[$m]:-}" ] || [ -n "${now[$m]:-}" ]; then c=$(csum $d); HITS=$((HITS+1))
      if [ -n "${REC[$m]:-}" ] && [ "${REC[$m]}" != $c ]; then echo "BROKEN at step $i: $d has the map recorded for ${WHERE[$m]} ($m) and content $c, not ${REC[$m]}"; echo "$HIST"; exit 1; fi
      if [ -n "${now[$m]:-}" ] && [ "${now[$m]}" != $c ]; then echo "BROKEN at step $i: two devices with map $m read differently ($c, ${now[$m]}); last $d"; echo "$HIST"; exit 1; fi
    else c=""; fi
    [ -n "$c" ] && now[$m]=$c || now[$m]=$(csum $d); done; }

lvcreate -q -V 16M -T $VG/$P -n f$NEXT >/dev/null; adopt f$NEXT; NEXT=1
for c in 0 1 2 3 4 5; do dd if=/dev/urandom of=/dev/$VG/f0 bs=4k count=1 seek=$((c*16)) oflag=direct conv=nocreat status=none; done
for i in $(seq $STEPS); do d=$(pick); c=$((RANDOM % 8)); o=$(( c*16 + (RANDOM % 2) )); r=$((RANDOM % 100))
  if   [ $r -lt 25 ]; then op="write $d chunk $c"; dd if=/dev/urandom of=/dev/$VG/$d bs=4k count=1 seek=$o oflag=direct conv=nocreat status=none
  elif [ $r -lt 35 ]; then op="write-buffered $d chunk $c"; dd if=/dev/urandom of=/dev/$VG/$d bs=4k count=1 seek=$o conv=nocreat status=none
  elif [ $r -lt 43 ]; then op="write-same-bytes $d chunk $c"; dd if=/dev/$VG/$d bs=4k count=1 skip=$o iflag=direct status=none | dd of=/dev/$VG/$d bs=4k seek=$o oflag=direct conv=nocreat status=none
  elif [ $r -lt 55 ]; then op="discard $d chunk $c"; blkdiscard -o $((c*65536)) -l 65536 /dev/$VG/$d
  elif [ $r -lt 60 ]; then op="discard-4k $d chunk $c"; blkdiscard -o $((o*4096)) -l 4096 /dev/$VG/$d 2>/dev/null
  elif [ $r -lt 80 ]; then
    if [ ${#DEVS[@]} -ge 6 ]; then x=$(pick); op="delete $x"; [ ${#DEVS[@]} -gt 1 ] && drop $x
    else newdev; n=$NEW; op="snapshot $d as $n"; lvcreate -q -s -kn $VG/$d -n $n >/dev/null; lvchange -q -ay -K $VG/$n >/dev/null; adopt $n; record $n; fi
  elif [ $r -lt 90 ]; then op="delete $d"; [ ${#DEVS[@]} -gt 1 ] && drop $d || op="none"
  else op="reload pool"; for x in "${DEVS[@]}"; do lvchange -q -an $VG/$x >/dev/null; done; lvchange -q -an $VG/$P >/dev/null; lvchange -q -ay $VG/$P >/dev/null
    for x in "${DEVS[@]}"; do lvchange -q -ay -K $VG/$x >/dev/null; done; fi
  HIST="$HIST$i $op"$'\n'; check
done
echo "$STEPS steps (seed ${2:-1}): $(grep -c snapshot <<<"$HIST") snapshots, $(grep -c '^[0-9]* write' <<<"$HIST") writes, $(grep -c discard <<<"$HIST") discards, $(grep -c delete <<<"$HIST") deletions, $(grep -c reload <<<"$HIST") pool reloads; $CHECKS map reads, $HITS of them equal to a recorded or a sibling map and compared by a full read; no device with an equal map and other content"
for x in "${DEVS[@]}"; do lvremove -q -f $VG/$x >/dev/null; done; lvremove -q -f $VG/$P >/dev/null
