#!/bin/bash
# attack.sh: the independent verifier's attacks on memory image identity. It tries to make mvn.sh accept a restore it
# should refuse. Run after `demo.sh setup` and one `demo.sh` run (it needs the gold volume).
#
#   MICROVM_SSH=<ssh target> verify/attack.sh NAME...     NAME: stale toctou sidecar forge failopen onsnap image verity
#                                                               crash fork attach
#
# Each attack prints the command it ran and the supervisor's exit code and last lines. Exit 3 is a refusal, 0 an
# accepted restore. Nothing here changes the spike's scripts; `crash` runs a copy of mvn.sh with crash points added.
set -uo pipefail
if [ "${1:-}" != --on-machine ]; then
  : "${MICROVM_SSH:?set MICROVM_SSH to the ssh target of the test machine}"
  here=$(cd "$(dirname "$0")" && pwd)
  ssh "$MICROVM_SSH" 'mkdir -p /var/tmp/microvm-node/verify' && scp -q "$here"/*.sh "$MICROVM_SSH":/var/tmp/microvm-node/verify/ || exit 1
  exec ssh "$MICROVM_SSH" "sudo bash /var/tmp/microvm-node/verify/attack.sh --on-machine $*"
fi
shift
W=/var/lib/mvn; D=/var/tmp/microvm-node; M="bash $D/mvn.sh"; T=/var/tmp/microvm-node/verify/tmp; mkdir -p $T
export PGCONNECT_TIMEOUT=2 PGUSER=postgres PGDATABASE=postgres LVM_SUPPRESS_FD_WARNINGS=1; PATH=$PATH:/usr/lib/postgresql/16/bin
q() { local n=$1; shift; ip netns exec mvn-$n psql -qAt -h 10.78.0.2 "$@"; }
agent() { echo "$2" | ip netns exec mvn-$1 socat -t 60 - TCP:10.78.0.2:7000; }
val() { tr ' ' '\n' <<<"$2" | sed -n "s/^$1=//p" | tail -1; }
say() { echo; echo "## $*"; }
# try WHAT command...: run it, print the exit code and its last lines
try() { local what=$1 out rc; shift; out=$("$@" 2>&1); rc=$?; OUT=$out; RC=$rc
  echo "  $what => exit $rc: $(tail -2 <<<"$out" | tr '\n' ' ' | cut -c1-330)"; }
vmms() { pgrep -f "$W/bin/cloud-hypervisor --" | wc -l; }
lvlist() { lvs --noheadings -o lv_name,lv_tags mvn | grep -vE '^ *(pool|gold|fz)' | awk '{printf "%s[%s] ", $1, $2}'; }
# The block map of one thin device, read as mvn.sh reads it (its mapdump), for the attacks that need the lines.
mapdump() { local tid; tid=$(lvs --noheadings -o thin_id mvn/$1 | tr -d ' ')
  [ -e /dev/mvn/$1 ] && blockdev --flushbufs /dev/mvn/$1 2>/dev/null
  ( flock 8; dmsetup message mvn-pool-tpool 0 release_metadata_snap 2>/dev/null
    dmsetup message mvn-pool-tpool 0 reserve_metadata_snap || exit 1
    thin_dump -m --dev-id $tid /dev/mapper/mvn-pool_tmeta | grep -E '<(single|range)_mapping' | tr -d ' \t'
    dmsetup message mvn-pool-tpool 0 release_metadata_snap ) 8>$W/pool.lock; }
clean() { local d
  for d in $W/inst/*/; do [ -d "$d" ] && $M rm "$(basename $d)" >/dev/null 2>&1; done
  pkill -9 -f "$W/bin/cloud-hypervisor --" 2>/dev/null; sleep 0.2
  for d in $(ip netns list | awk '/^mvn-/{print $1}'); do ip netns del $d; done
  for d in $(lvs --noheadings -o lv_name mvn 2>/dev/null | tr -d ' ' | grep -E '^(ck-|v-)'); do lvremove -q -f mvn/$d >/dev/null; done
  rm -rf $W/ckpt/* $W/id/* $W/inst/* $T/*; }
# base: instance A asleep on its own volume, which nothing has written since checkpoint C (snapshot S, directory CKD)
base() { clean; lvs mvn/gold >/dev/null 2>&1 || { echo "no gold volume: run demo.sh once first"; exit 1; }
  $M start A --from gold >/dev/null || exit 1
  q A -c "insert into w(who) select 'base' from generate_series(1,50)" -c checkpoint >/dev/null
  local out; out=$($M checkpoint A --stop 2>&1); C=$(val identity "$out"); [ ${#C} = 64 ] || { echo "base checkpoint failed: $out"; exit 1; }
  CKD=$(readlink -f $W/id/$C); S=$(jq -r .volume.snapshot $CKD/manifest.json)
  # a chunk in the middle of the volume that the snapshot maps (the origin block of its 20th mapping line)
  BLK=$(sed -n '20p' $CKD/volume.map | sed -E 's/.*origin_(begin|block)="([0-9]+)".*/\2/'); }
# moved_on: A wakes on its own volume, commits 100 rows and stops cleanly. The old image C must now be refused on v-A.
moved_on() { $M restore $C --name A --volume v-A >/dev/null 2>&1
  q A -c "insert into w(who) select 'late' from generate_series(1,100)" -c checkpoint >/dev/null; $M stop A --clean >/dev/null; }

# 1. Is the block map read from metadata that is current?
a_stale() { say "stale: a write the writer did not sync, then a restore at once"
  base; echo "  mvn.sh reads the map after 'blockdev --flushbufs' and 'reserve_metadata_snap' (which commits). Chunk $BLK is mapped."
  dd if=/dev/urandom of=/dev/mvn/v-A bs=4k count=1 seek=$((BLK*16)) status=none
  echo "  map read with no flush right after a buffered write: $(thin_dump_noflush v-A | sha256sum | cut -c1-12), manifest ${MAPSUM:=$(jq -r .volume.map_sha256 $CKD/manifest.json | cut -c1-12)}"
  try "buffered 4 KiB write to mapped chunk $BLK, no sync; restore C --volume v-A" $M restore $C --name A --volume v-A
  base; dd if=/dev/urandom of=/dev/mvn/v-A bs=4k count=1 seek=$((BLK*16)) oflag=direct status=none
  try "direct write, no flush of the device; restore" $M restore $C --name A --volume v-A
  base; dd if=/dev/mvn/v-A bs=4k count=1 skip=$((BLK*16)) iflag=direct status=none | dd of=/dev/mvn/v-A bs=4k seek=$((BLK*16)) status=none
  try "the same bytes written back, buffered; restore (a refusal here is the safe direction)" $M restore $C --name A --volume v-A
  base; dd if=/dev/urandom of=/dev/mapper/mvn-v--A bs=4k count=1 seek=$((BLK*16)) status=none
  try "buffered write through the device's other name (/dev/mapper/mvn-v--A); restore" $M restore $C --name A --volume v-A
  base; dd if=/dev/urandom of=/dev/mvn/v-A bs=4k count=1 seek=$((1000000)) status=none
  try "buffered write to a chunk nothing maps (offset 4 GiB - 96 MiB); restore" $M restore $C --name A --volume v-A
  # a writer that never stops, racing the read of the map: 200 restores are not needed, one shows which way it falls
  # dd closes the device, and the last close of a block device writes its buffers out. A writer that keeps it open:
  base; python3 -I -c 'import os,sys,time
fd=os.open("/dev/mvn/v-A",os.O_WRONLY); os.pwrite(fd,os.urandom(4096),int(sys.argv[1])*65536); time.sleep(6)' $BLK & sleep 1
  echo "  a writer holds the device open with one unsynced 4 KiB page on chunk $BLK: map read with no flush $(thin_dump_noflush v-A | sha256sum | cut -c1-12), manifest $(jq -r .volume.map_sha256 $CKD/manifest.json | cut -c1-12)"
  try "restore with that writer still holding its unsynced page" $M restore $C --name A --volume v-A; wait
  # one writer that keeps the device open and dirties a new mapped chunk every 2 ms, from before the restore to after it
  base; sed -E 's/.*origin_(begin|block)="([0-9]+)".*/\2/' $CKD/volume.map > $T/chunks; touch $T/race
  python3 -I -c 'import os,sys,time
fd=os.open("/dev/mvn/v-A",os.O_WRONLY); n=0
for c in open(sys.argv[1]).read().split():
    if not os.path.exists(sys.argv[2]): break
    os.pwrite(fd,os.urandom(4096),int(c)*65536); n+=1; time.sleep(0.002)
print("  the writer dirtied",n,"chunks and never synced")' $T/chunks $T/race & sleep 0.3
  try "a writer dirtying a new mapped chunk every 2 ms, device held open, while the restore runs" $M restore $C --name A --volume v-A
  rm -f $T/race; wait; }
thin_dump_noflush() { local tid; tid=$(lvs --noheadings -o thin_id mvn/$1 | tr -d ' ')
  dmsetup message mvn-pool-tpool 0 release_metadata_snap 2>/dev/null; dmsetup message mvn-pool-tpool 0 reserve_metadata_snap
  thin_dump -m --dev-id $tid /dev/mapper/mvn-pool_tmeta | grep -E '<(single|range)_mapping' | tr -d ' \t'
  dmsetup message mvn-pool-tpool 0 release_metadata_snap; }

# 4. Time of check against time of use: a write after the volume check and before the hypervisor opens the device.
a_toctou() { say "toctou: a node write lands after the volume check, before the guest runs"
  base; head -c 4096 /dev/urandom > $T/junk
  # restore/config.json is written after every check has passed, just before the hypervisor starts
  ( until [ -e $W/inst/A/restore/config.json ]; do :; done
    dd if=$T/junk of=/dev/mvn/v-A bs=4k count=1 seek=$((BLK*16)) oflag=direct status=none; date +%s%N > $T/wrote ) &
  local t0; t0=$(date +%s%N); try "restore C --volume v-A, with a 4 KiB direct write to mapped chunk $BLK fired when the checks are over" $M restore $C --name A --volume v-A; wait
  local ps; ps=$(stat -c %Y.%N /proc/$(jq -r .pid $W/inst/A/record.json) 2>/dev/null)
  echo "  write finished $(( ($(cat $T/wrote) - t0)/1000000 )) ms after the request; the restore reported verify_volume done and total_ms=$(val total_ms "$OUT")"
  $M stop A >/dev/null     # no clean stop: whatever is on the volume now is what the node and the guest wrote before this point
  if dd if=/dev/mvn/v-A bs=4k count=1 skip=$((BLK*16)) iflag=direct status=none | cmp -s - $T/junk; then
    echo "  the volume the guest ran on holds the node's 4 KiB at chunk $BLK; the snapshot does not: $(dd if=/dev/mvn/v-A bs=4k count=1 skip=$((BLK*16)) iflag=direct status=none | sha256sum | cut -c1-12) against $(lvchange -q -ay -K mvn/$S; dd if=/dev/mvn/$S bs=4k count=1 skip=$((BLK*16)) iflag=direct status=none | sha256sum | cut -c1-12; lvchange -q -an mvn/$S)"
  else echo "  the node's 4 KiB is not on the volume (the guest rewrote the block, or the write lost the race)"; fi; }

# 5a. The manifest's map_sha256 against the sidecar file volume.map, which is what a restore compares with.
a_sidecar() { say "sidecar: volume.map replaced; manifest, identity and stamp untouched"
  base; mkdir -p /mnt/mvn-x; lvchange -q -ay -K mvn/$S >/dev/null; local h0 h1; h0=$(dd if=/dev/mvn/$S bs=4M iflag=direct status=none | sha256sum | cut -c1-12)
  mount /dev/mvn/$S /mnt/mvn-x && umount /mnt/mvn-x; h1=$(dd if=/dev/mvn/$S bs=4M iflag=direct status=none | sha256sum | cut -c1-12); lvchange -q -an mvn/$S >/dev/null
  echo "  snapshot $S mounted once on the node: full read $h0 before, $h1 after"
  try "control (the demonstration's step 8): restore C" $M restore $C --name X
  mapdump $S > $CKD/volume.map
  echo "  volume.map overwritten with the snapshot's present map: file $(sha256sum < $CKD/volume.map | cut -c1-12), manifest map_sha256 $(jq -r .volume.map_sha256 $CKD/manifest.json | cut -c1-12), manifest still hashes to the identity: $([ "$(jq -S -c 'del(.identity)' $CKD/manifest.json | tr -d '\n' | sha256sum | cut -d' ' -f1)" = $C ] && echo yes || echo no)"
  try "restore C (same identity asked for)" $M restore $C --name X
  echo "  VMMs running: $(vmms); X answers: $(q X -c 'select count(*) from w' 2>&1 | tail -1) rows"; }

# 5b. A consistent forgery: everything recomputed, the stamp included. Root on the node can do this; the rule does not claim otherwise.
a_forge() { say "forge: a new snapshot of the moved-on volume, a new manifest, a new identity, a new stamp"
  base; moved_on; try "control: restore C --volume v-A after 100 rows" $M restore $C --name A --volume v-A
  lvremove -q -f mvn/$S >/dev/null; lvcreate -q -s mvn/v-A -n $S >/dev/null; mapdump $S > $CKD/volume.map
  jq --arg u "$(lvs --noheadings -o lv_uuid mvn/$S | tr -d ' ')" --argjson t "$(lvs --noheadings -o thin_id mvn/$S | tr -d ' ')" --arg m "$(sha256sum < $CKD/volume.map | cut -d' ' -f1)" \
     '.volume.snapshot_uuid=$u | .volume.thin_id=$t | .volume.map_sha256=$m | del(.identity)' $CKD/manifest.json > $T/m.json
  local NEW; NEW=$(jq -S -c . $T/m.json | tr -d '\n' | sha256sum | cut -d' ' -f1)
  jq -S --arg i $NEW '.identity=$i' $T/m.json > $CKD/manifest.json; lvchange -q --addtag ngid_$NEW mvn/$S >/dev/null; ln -sfn ../ckpt/$(basename $CKD) $W/id/$NEW
  try "restore under the old identity" $M restore $C --name A --volume v-A
  try "restore under the forged identity ${NEW:0:12}" $M restore $NEW --name A --volume v-A
  echo "  A answers with $(q A -c "select count(*) from w where who='late'" 2>&1 | tail -1) of the 100 later rows"; }

# 5c. What the map reader does when thin_dump fails: a thin_dump that exits 1, put first in PATH (a failure injected, not found).
a_failopen() { say "failopen: thin_dump fails on this node"
  mkdir -p $T/..; local shim=/var/tmp/microvm-node/verify/shim; mkdir -p $shim; printf '#!/bin/sh\necho "thin_dump: injected failure" >&2\nexit 1\n' > $shim/thin_dump; chmod +x $shim/thin_dump
  base; moved_on
  try "thin_dump fails only at the restore: restore C --volume v-A (moved on)" env PATH=$shim:$PATH $M restore $C --name A --volume v-A
  clean; $M start A --from gold >/dev/null
  local out; out=$(PATH=$shim:$PATH $M checkpoint A --stop 2>&1); C=$(val identity "$out"); CKD=$(readlink -f $W/id/$C)
  echo "  a checkpoint taken while thin_dump fails: exit status hidden, identity ${C:0:12}, manifest mapped_ranges $(jq -r .volume.mapped_ranges $CKD/manifest.json), volume.map $(stat -c %s $CKD/volume.map) bytes"
  moved_on_cold() { $M start A >/dev/null 2>&1; q A -c "insert into w(who) select 'late' from generate_series(1,100)" -c checkpoint >/dev/null; $M stop A --clean >/dev/null; }
  moved_on_cold
  try "thin_dump works again: restore C --volume v-A (moved on)" $M restore $C --name A --volume v-A
  try "thin_dump still fails: restore C --volume v-A (moved on)" env PATH=$shim:$PATH $M restore $C --name A --volume v-A
  echo "  A answers with $(q A -c "select count(*) from w where who='late'" 2>&1 | tail -1) of the 100 later rows"
  $M stop A >/dev/null 2>&1; $M start B --from gold >/dev/null 2>&1; $M stop B --clean >/dev/null
  try "thin_dump still fails: restore C (image of A) --volume v-B (another instance's)" env PATH=$shim:$PATH $M restore $C --name X --volume v-B
  rm -rf $shim; }

# 5d. "The platform never writes that snapshot": the snapshot itself presented as the volume.
a_onsnap() { say "onsnap: the snapshot itself presented as the volume"
  base; try "restore C --name X --volume $S" $M restore $C --name X --volume $S
  q X -c "insert into w(who) values ('on-the-snapshot')" -c checkpoint >/dev/null 2>&1; $M stop X --clean >/dev/null
  try "restore C again, on a new child" $M restore $C --name Y
  try "wake A on its own volume" $M restore $C --name A --volume v-A; }

# 6. The image files.
a_image() { say "image: swapped, cut and altered files (hashed path)"
  base; $M start B --from gold >/dev/null; local out CB; out=$($M checkpoint B --stop 2>&1); CB=$(readlink -f $W/id/$(val identity "$out"))
  local f=$CKD/memory-ranges sz; sz=$(stat -c %s $f); mv $f $T/keep
  echo "  memory-ranges is $sz bytes; instance B's is $(stat -c %s $CB/memory-ranges)"
  cp $CB/memory-ranges $f; try "another instance's memory-ranges of the same size" $M restore $C --name X
  cp $T/keep $f; truncate -s -4096 $f; try "memory-ranges cut by 4 KiB" $M restore $C --name X
  truncate -s $sz $f; try "cut and padded back to size with zeros" $M restore $C --name X
  cp $T/keep $f; local was; was=$(dd if=$f bs=1 skip=$((sz-100)) count=1 status=none | od -An -tx1 | tr -d ' ')
  printf "\\x$([ "$was" = 5a ] && echo a5 || echo 5a)" | dd of=$f bs=1 seek=$((sz-100)) conv=notrunc status=none
  try "one byte changed 100 bytes before the end (was $was)" $M restore $C --name X
  mv $T/keep $f; cp $CKD/state.json $T/state.keep; sed -i '0,/1/s//2/' $CKD/state.json; try "one digit changed in state.json" $M restore $C --name X
  cp $T/state.keep $CKD/state.json; cp $CKD/config.json $T/config.keep; jq '.memory.size=2147483648' $T/config.keep > $CKD/config.json; try "config.json edited" $M restore $C --name X
  cp $T/config.keep $CKD/config.json; try "all put back: restore C" $M restore $C --name X; $M rm X >/dev/null
  try "MVN_SKIP_IMAGE_HASH=1 from the caller, memory-ranges of instance B (the switch fork uses)" env MVN_SKIP_IMAGE_HASH=1 bash -c "mv $f $T/keep; cp $CB/memory-ranges $f; $M restore $C --name X; rc=\$?; mv $T/keep $f; exit \$rc"
  echo "  X answers: $(q X -c 'select count(*) from w' 2>&1 | tail -1 | cut -c1-120)"; }

a_verity() { say "verity: the sealed path"
  base; $M restore $C --name A --volume v-A >/dev/null; sleep 2
  local out CV VD f sz; out=$(MVN_VERITY=1 $M checkpoint A --stop 2>&1); CV=$(val identity "$out"); VD=$(readlink -f $W/id/$CV); f=$VD/memory-ranges; sz=$(stat -c %s $f)
  [ ${#CV} = 64 ] || { echo "  sealed checkpoint failed: $out"; return; }
  echo "  sealed: $(jq -c '.memory | map_values(has("verity"))' $VD/manifest.json) (true = recorded by fs-verity digest)"
  echo "  write one byte into the sealed file: $(printf x | dd of=$f bs=1 seek=$((sz-100)) conv=notrunc 2>&1 | tail -1)"
  echo "  truncate the sealed file: $(truncate -s -4096 $f 2>&1)"
  mv $f $T/sealed; cp $T/sealed $f; printf x | dd of=$f bs=1 seek=$((sz-100)) conv=notrunc status=none
  try "replaced by an unsealed copy with one byte changed near the end" $M restore $CV --name X
  fsverity enable $f; try "the altered copy sealed as well" $M restore $CV --name X
  rm -f $f; cp $T/sealed $f; try "replaced by an unsealed, byte-identical copy" $M restore $CV --name X
  rm -f $f; mv $T/sealed $f; sed -i '0,/1/s//2/' $VD/state.json; try "sealed image put back; one digit changed in state.json (not sealed)" $M restore $CV --name X; }

# 7. Kills during a restore and a fork. mvn-crash.sh is mvn.sh with four more crash points, made here by sed.
a_crash() { say "crash: the supervisor killed during a restore and during a fork"
  local MC="bash $D/mvn-crash.sh"
  sed -e 's|^  lvchange -q -ay -K \$VG/\$vol >/dev/null$|  crash restore-after-child\n&|' -e 's|^  write_record \$n \$! \$vol$|  crash before-record\n&|' \
      -e 's|^  lvcreate -q -s \$VG/\$SNAP -n \$snap .*|&\n  crash fork-after-snap|' -e 's|^  commit_manifest \$ck \$n \$snap \$id$|&\n  crash fork-after-manifest|' $D/mvn.sh > $D/mvn-crash.sh
  echo "  crash points added: $(grep -c '^  crash ' $D/mvn-crash.sh) (expected 5: two before-record, one each of the others)"
  left() { echo "  left: VMMs $(vmms); volumes $(lvlist); checkpoints $(ls $W/ckpt | wc -l) ($(ls $W/ckpt/*/manifest.json 2>/dev/null | wc -l) with a manifest); instance directories: $(ls $W/inst | tr '\n' ' ')"; }
  base; left
  try "restore C --name R, killed after the child volume is made" env MVN_CRASH=restore-after-child $MC restore $C --name R; left
  try "recover" $M recover; left
  try "the same restore again" $M restore $C --name R
  try "restore --name R --volume v-R (the child the kill left)" $M restore $C --name R --volume v-R; $M rm R >/dev/null; left
  try "restore C --name R, killed after the hypervisor starts and before its record is written" env MVN_CRASH=before-record $MC restore $C --name R; sleep 1; left
  try "recover" $M recover; left
  try "the same restore again" $M restore $C --name R
  try "restore --name R --volume v-R, with the unrecorded hypervisor still running on v-R" timeout 20 $M restore $C --name R --volume v-R; left
  echo "  hypervisors with v-R open: $(for p in $(pgrep -f "$W/bin/cloud-hypervisor --"); do ls -l /proc/$p/fd 2>/dev/null | grep -q "$(readlink -f /dev/mvn/v-R)" && echo -n "$p "; done)"
  tail -3 $W/inst/R/vmm.out 2>/dev/null | cut -c1-300 | sed 's/^/  vmm.out: /'
  try "rm R" $M rm R; left; pkill -9 -f "$W/bin/cloud-hypervisor --"; sleep 0.3
  base
  try "fork C --name F, killed after the fork's frozen snapshot is made" env MVN_CRASH=fork-after-snap $MC fork $C --name F; left
  try "recover" $M recover; left
  try "fork C --name F, killed after the fork's manifest is written" env MVN_CRASH=fork-after-manifest $MC fork $C --name F; left
  try "recover" $M recover; left
  try "the same fork again" $M fork $C --name F; left; rm -f $D/mvn-crash.sh; }

# 8. Fork: the same Postgres timeline in two places.
a_fork() { say "fork: system identifier, timeline and WAL segment names on both sides"
  clean; $M start A --from gold >/dev/null; local out C1; out=$($M checkpoint A 2>&1); C1=$(val identity "$out")
  $M fork $C1 --name F >/dev/null 2>&1; local S1; S1=$(jq -r .volume.snapshot $W/id/$C1/manifest.json)
  for n in A F; do echo "  $n: system identifier $(q $n -c "select system_identifier from pg_control_system()"), timeline $(q $n -c "select timeline_id from pg_control_checkpoint()"), archive_mode $(q $n -c "show archive_mode"), volume $(jq -r .volume $W/inst/$n/record.json)"; done
  q A -c "insert into w(who) select 'A-side' from generate_series(1,200)" >/dev/null; q F -c "insert into w(who) select 'F-side' from generate_series(1,300)" >/dev/null
  for n in A F; do local seg; seg=$(q $n -c "select pg_walfile_name(pg_switch_wal())"); sleep 0.5
    echo "  $n closed WAL segment $seg, sha256 $(agent $n "sha256sum /pg/data/pg_wal/$seg" | cut -c1-16)"; done
  # pool blocks each side has mapped since the checkpoint: the two sets must not meet
  expand() { sed -E 's/.*origin_(begin|block)="([0-9]+)"data_(begin|block)="([0-9]+)"(length="([0-9]+)")?time="([0-9]+)".*/\2 \4 \6 \7/' | awk 'NF==3{print $1,$2,$3; next} {for(i=0;i<$3;i++) print $1+i,$2+i,$4}' | sort; }
  expand < $W/id/$C1/volume.map > $T/map-S
  for n in A F; do mapdump v-$n | expand | comm -23 - $T/map-S | awk '{print $2}' | sort -u > $T/new-$n; done
  echo "  pool blocks mapped since the checkpoint: A $(wc -l < $T/new-A), F $(wc -l < $T/new-F), in both $(comm -12 $T/new-A $T/new-F | wc -l)"
  agent F 'touch /pg/data/standby.signal; chown postgres /pg/data/standby.signal; su postgres -c "/usr/lib/postgresql/16/bin/pg_ctl -D /pg/data restart -m fast -w -l /tmp/pg.log && /usr/lib/postgresql/16/bin/pg_ctl -D /pg/data promote -w"' >/dev/null 2>&1; sleep 1
  echo "  F after a restart into recovery and a promotion: system identifier $(q F -c "select system_identifier from pg_control_system()"), timeline $(q F -c "select timeline_id from pg_control_checkpoint()"), history files: $(agent F 'ls /pg/data/pg_wal | grep history' | tr '\n' ' ')"; }

# The volume of a running instance presented to a second restore.
a_attach() { say "attach: one volume, two hypervisors"
  base; try "wake A on its own volume" $M restore $C --name A --volume v-A
  try "restore C --name X --volume v-A while A runs on v-A" timeout 25 $M restore $C --name X --volume v-A
  echo "  VMMs running: $(vmms); hypervisors with v-A open: $(for p in $(pgrep -f "$W/bin/cloud-hypervisor --"); do ls -l /proc/$p/fd 2>/dev/null | grep -q "$(readlink -f /dev/mvn/v-A)" && echo -n "$p "; done)"
  tail -3 $W/inst/X/vmm.out 2>/dev/null | cut -c1-300 | sed 's/^/  X vmm.out: /'; }

# 1, again: an unsynced write that sits in the cache of a device stacked on the volume (the spike stacks none).
a_stacked() { say "stacked: a device on top of the volume holds an unsynced write"
  base; head -c 4096 /dev/urandom > $T/junk; dmsetup create mvn-top --table "0 $(blockdev --getsz /dev/mvn/v-A) linear /dev/mvn/v-A 0"
  python3 -I -c 'import os,sys,time
fd=os.open("/dev/mapper/mvn-top",os.O_WRONLY); os.pwrite(fd,open(sys.argv[2],"rb").read(),int(sys.argv[1])*65536); time.sleep(5)' $BLK $T/junk & sleep 1
  try "restore C --volume v-A, 1 s after a write to chunk $BLK returned to a writer on the stacked device" $M restore $C --name A --volume v-A
  wait; sleep 0.5; dmsetup remove mvn-top
  dd if=/dev/mvn/v-A bs=4k count=1 skip=$((BLK*16)) iflag=direct status=none | cmp -s - $T/junk && echo "  the writer has closed: its 4 KiB is on v-A, under the guest that was just restored" || echo "  the 4 KiB is not on v-A"; }

# The same pause: is the volume still when the snapshot is taken? Sleep under load, then compare the stopped volume's
# map with its snapshot's. Any write that reached the volume after the snapshot changes the volume's map.
a_inflight() { say "inflight: checkpoints with --stop under pgbench (8 clients); the stopped volume's map against its snapshot's"
  base; $M restore $C --name A --volume v-A >/dev/null; local mode i out id pp eq ne fail
  for mode in together serial; do eq=0; ne=0; fail=0
    for i in 1 2 3 4 5 6; do
      ip netns exec mvn-A pgbench -n -c 8 -j 2 -T 30 -h 10.78.0.2 >/dev/null 2>&1 & pp=$!; sleep 2.5
      if [ $mode = together ]; then out=$(MVN_PARALLEL=1 $M checkpoint A --stop 2>&1); else out=$($M checkpoint A --stop 2>&1); fi
      kill $pp 2>/dev/null; wait $pp 2>/dev/null; id=$(val identity "$out")
      [ ${#id} = 64 ] || { fail=$((fail+1)); echo "  $mode $i: no checkpoint: $(tail -1 <<<"$out" | cut -c1-160)"; $M recover >/dev/null 2>&1; continue; }
      if [ "$($M mapsum v-A)" = "$(jq -r .volume.map_sha256 $W/id/$id/manifest.json)" ]; then eq=$((eq+1))
      else ne=$((ne+1)); echo "  $mode $i: the stopped volume's map differs from its snapshot's in $(diff <(mapdump v-A | sort) <(sort $W/id/$id/volume.map) | grep -c '^[<>]') lines"; fi
      $M restore $id --name A --volume v-A >/dev/null 2>&1 || $M start A >/dev/null 2>&1
      [ "$(q A -c 'select 1' 2>/dev/null)" = 1 ] || { echo "  $mode $i: A does not answer after the wake"; break; }
    done; echo "  image and snapshot $mode: $eq equal, $ne different, $fail not taken"; done; }

# The read-only root image: the manifest names it by the SHA-256 in its file name. One byte of its last block changed.
a_root() { say "root: the root image changed in place under its name"
  base; local r sz was; r=$W/img/$(jq -r .root $CKD/manifest.json); sz=$(stat -c %s $r); was=$(dd if=$r bs=1 skip=$((sz-1)) count=1 status=none | od -An -tx1 | tr -d ' ')
  printf "\\x$([ "$was" = 5a ] && echo a5 || echo 5a)" | dd of=$r bs=1 seek=$((sz-1)) conv=notrunc status=none
  try "restore C with the last byte of the root image changed (was $was)" $M restore $C --name X
  printf "\\x$was" | dd of=$r bs=1 seek=$((sz-1)) conv=notrunc status=none
  echo "  byte put back: the file hashes to its name again: $([ "rootfs-$(sha256sum $r | cut -d' ' -f1).ext4" = "$(basename $r)" ] && echo yes || echo NO)"; }

for a in "$@"; do a_$a; done
clean; echo; echo "left after the attacks: VMMs $(vmms); volumes $(lvlist)"
