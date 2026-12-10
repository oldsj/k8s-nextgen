#!/bin/bash
# mvn.sh: a small supervisor that drives Cloud Hypervisor the way the node agent drives a sandbox, to test "memory
# image identity" (ADR 0019). One command per call, as root, on the machine setup.sh prepared. Like the node agent's
# runtime it keeps one directory per instance with a record of the process it started (PID and start time), the VMM
# outlives the command that started it, and every state change is a rename.
#
#   start NAME [--from LV]          cold boot on the instance's volume v-NAME (made empty, or as a child of LV)
#   stop NAME [--clean]             stop the VMM (--clean: stop Postgres and unmount in the guest first)
#   rm NAME                         stop, and remove the instance's volume, namespace and directory
#   checkpoint NAME [--stop]        pause; memory image; thin snapshot; resume (or stop); then the manifest
#   restore ID --name NAME [--volume LV] [--mode copy|ondemand|copyonwrite]
#                                   start from a memory image, on a new child of its snapshot, or on LV if LV is
#                                   in exactly the state the manifest records; anything else is REFUSED (exit 3)
#   fork ID --name NAME             a second instance on a copy-on-write child of the snapshot, with its own identity
#   recover                         what the next start does after a kill: finish or remove what was left half done
#   mapsum LV                       print the digest of a thin device's block map
#   MVN_VERITY=1 checkpoint ...     also seal the memory image with fs-verity; a restore then checks its digest, not its bytes
#   MVN_PARALLEL=1 checkpoint ...   start the memory image and the thin snapshot together inside the pause
#   freeze NAME MS                  pause for MS milliseconds and resume, with no image and no snapshot (a control)
#
# State: /var/lib/mvn/inst/NAME (record.json, api.sock, serial.log), /var/lib/mvn/ckpt/NONCE (the memory image,
# volume.map, intent.json, and manifest.json once complete), /var/lib/mvn/id/IDENTITY -> the checkpoint's directory.
set -uo pipefail
W=${MVN_DIR:-/var/lib/mvn}; B=$W/bin; VG=mvn; POOL=pool
CH=$B/cloud-hypervisor; CHR=$B/ch-remote; MEM=${MVN_MEM_MIB:-1024}
CMDLINE="console=ttyS0 reboot=k panic=1 root=/dev/vda ro init=/sbin/mvm-init"
export PGCONNECT_TIMEOUT=2 PGUSER=postgres PGDATABASE=postgres LVM_SUPPRESS_FD_WARNINGS=1

ms() { echo $(( $(date +%s%N) / 1000000 )); }
die() { echo "mvn: $*" >&2; exit 1; }
refuse() { echo "REFUSED: $*" >&2; exit 3; }
# A named crash point: the supervisor kills itself with SIGKILL, so nothing after it runs and no handler tidies up.
crash() { [ "${MVN_CRASH:-}" = "$1" ] || return 0; echo "mvn: crash point $1: supervisor killed" >&2; kill -9 $$; }
lvq() { lvs --noheadings -o "$1" "$VG/$2" 2>/dev/null | tr -d ' '; }
lv_exists() { lvs "$VG/$1" >/dev/null 2>&1; }
lv_tags() { lvs --noheadings -o lv_tags "$VG/$1" 2>/dev/null | tr ',' '\n' | tr -d ' '; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
rootimg() { ls $W/img/rootfs-*.ext4 | head -1; }
idir() { echo $W/inst/$1; }
rec() { jq -r ".$2 // empty" "$(idir $1)/record.json" 2>/dev/null; }
pstart() { awk '{print $22}' /proc/$1/stat 2>/dev/null; }
alive() { local p; p=$(rec $1 pid); [ -n "$p" ] && [ -n "$(pstart $p)" ] && [ "$(pstart $p)" = "$(rec $1 pid_start)" ]; }
api() { local n=$1; shift; $CHR --api-socket "$(idir $n)/api.sock" "$@"; }
netup() { local ns=mvn-$1; ip netns list | grep -qw $ns && return 0
  ip netns add $ns; ip -n $ns link set lo up; ip -n $ns tuntap add tap0 mode tap
  ip -n $ns addr add 10.78.0.1/24 dev tap0; ip -n $ns link set tap0 up; }
agent() { echo "$2" | ip netns exec mvn-$1 socat -t ${3:-30} - TCP:10.78.0.2:7000; }
# wait_q NAME T0: milliseconds from T0 to the first answered query
wait_q() { local n=$1 t0=$2
  until timeout 0.3 ip netns exec mvn-$n psql -qAt -h 10.78.0.2 -c 'select 1' >/dev/null 2>&1; do
    sleep 0.01; [ $(( $(ms) - t0 )) -gt 60000 ] && return 1; done; echo $(( $(ms) - t0 )); }
write_record() { local d; d=$(idir $1)
  jq -n --arg n $1 --argjson p $2 --arg s "$(pstart $2)" --arg v $3 '{name:$n,pid:$p,pid_start:$s,volume:$v}' > $d/record.tmp
  mv $d/record.tmp $d/record.json; }

# The block map of one thin device: one line per mapped range, with the pool block it points at and the pool time it
# was written at. Read from a metadata snapshot of the pool, which commits the pool's metadata first, so it is current
# and works while the device is in use. After a snapshot every first write to a block changes this map (see the note).
mapdump() {
  local lv=$1 tid; tid=$(lvq thin_id $lv); [ -n "$tid" ] || return 1
  [ -e /dev/$VG/$lv ] && blockdev --flushbufs /dev/$VG/$lv 2>/dev/null     # push buffered writes down to the pool
  ( flock 8
    dmsetup message $VG-$POOL-tpool 0 release_metadata_snap 2>/dev/null    # one left by a killed run
    dmsetup message $VG-$POOL-tpool 0 reserve_metadata_snap || exit 1
    thin_dump -m --dev-id $tid /dev/mapper/$VG-${POOL}_tmeta | grep -E '<(single|range)_mapping' | tr -d ' \t'
    dmsetup message $VG-$POOL-tpool 0 release_metadata_snap
  ) 8>$W/pool.lock
}

cmd_start() {
  local n=$1 from="" d vol t0 a; shift; [ "${1:-}" = --from ] && from=$2
  d=$(idir $n); vol=v-$n; mkdir -p $d; alive $n && die "$n is running"
  if ! lv_exists $vol; then
    if [ -n "$from" ]; then lvcreate -q -s -kn $VG/$from -n $vol >/dev/null || die "child of $from failed"
    else lvcreate -q -V 4G -T $VG/$POOL -n $vol >/dev/null || die "new volume failed"
      mkfs.ext4 -q -F /dev/$VG/$vol || die "mkfs failed"; fi
    lvchange -q --addtag ng_inst_$n $VG/$vol >/dev/null
  fi
  lvchange -q -ay -K $VG/$vol >/dev/null; netup $n; rm -f $d/api.sock; t0=$(ms)
  ip netns exec mvn-$n setsid $CH --api-socket $d/api.sock --event-monitor path=$d/events.log \
    --kernel $W/img/vmlinux --cmdline "$CMDLINE" --cpus boot=2 --memory size=${MEM}M \
    --disk path=$(rootimg),readonly=on,image_type=raw path=/dev/$VG/$vol,image_type=raw,direct=on \
    --net tap=tap0,mac=06:00:0a:4e:00:02 --serial file=$d/serial.log --console off >$d/vmm.out 2>&1 9>&- &
  write_record $n $! $vol
  a=$(wait_q $n $t0) || die "$n: Postgres did not answer"
  echo "started=$n volume=$vol boot_ms=$a"
}

cmd_stop() {
  local n=$1 p i; p=$(rec $n pid)
  if alive $n; then
    [ "${2:-}" = --clean ] && agent $n 'su postgres -c "/usr/lib/postgresql/16/bin/pg_ctl -D /pg/data stop -m fast" >/dev/null; sync; umount /pg; sync' >/dev/null 2>&1
    api $n shutdown-vmm >/dev/null 2>&1
    for i in $(seq 100); do alive $n || break; sleep 0.02; done
    alive $n && kill -9 $p
    while alive $n; do sleep 0.02; done
  fi
  echo "stopped=$n"
}

cmd_rm() {
  local n=$1; cmd_stop $n >/dev/null
  ip netns del mvn-$n 2>/dev/null
  lv_exists v-$n && lvremove -q -f $VG/v-$n >/dev/null
  rm -rf "$(idir $n)"; echo "removed=$n"
}

# Write the manifest for the memory image in CK and the snapshot SNAP. The identity is the SHA-256 of the manifest
# without its identity field, keys sorted. The snapshot is stamped with it before the manifest appears, and the rename
# of the manifest is the moment the checkpoint exists. Sets ID.
commit_manifest() {
  local ck=$1 inst=$2 snap=$3 parent=$4 body f mem='{}'
  mapdump $snap > $ck/volume.map || die "cannot read the block map of $snap"
  for f in config.json state.json memory-ranges; do
    mem=$(jq -c --arg f $f --arg h "$(sha $ck/$f)" --argjson s "$(stat -c %s $ck/$f)" '.[$f]={sha256:$h,size:$s}' <<<"$mem"); done
  if [ "${MVN_VERITY:-}" = 1 ]; then      # seal the image with fs-verity: no more writes, and every page is checked as it is read
    fsverity measure $ck/memory-ranges >/dev/null 2>&1 || fsverity enable $ck/memory-ranges || die "fs-verity"
    mem=$(jq -c --arg v "$(fsverity measure $ck/memory-ranges | cut -d' ' -f1)" '."memory-ranges".verity=$v' <<<"$mem"); fi
  body=$(jq -n -S -c --arg inst $inst --arg nonce "$(basename $ck)" --arg parent "$parent" --arg at "$(date -u +%FT%TZ)" \
    --arg chv "$($CH --version)" --arg chs "$(sha $CH)" --argjson mem "$mem" --arg root "$(basename $(rootimg))" \
    --arg snap $snap --arg suuid "$(lvq lv_uuid $snap)" --arg puuid "$(lvq lv_uuid $POOL)" --argjson tid "$(lvq thin_id $snap)" \
    --argjson size "$(lvs --noheadings --units b --nosuffix -o lv_size $VG/$snap | tr -d ' ')" \
    --arg map "$(sha $ck/volume.map)" --argjson ranges "$(wc -l < $ck/volume.map)" \
    '{format:1,instance:$inst,nonce:$nonce,parent:$parent,taken_at:$at,
      runtime:{name:"cloud-hypervisor",version:$chv,sha256:$chs},memory:$mem,root:$root,
      volume:{vg:"mvn",pool_uuid:$puuid,snapshot:$snap,snapshot_uuid:$suuid,thin_id:$tid,size_bytes:$size,
              map_sha256:$map,mapped_ranges:$ranges}}') || die "manifest"
  ID=$(printf %s "$body" | sha256sum | cut -d' ' -f1)
  lvchange -q --addtag ngid_$ID $VG/$snap >/dev/null || die "cannot stamp $snap"
  crash after-stamp
  sync $ck/config.json $ck/state.json $ck/memory-ranges $ck/volume.map
  jq -S --arg id $ID '.identity=$id' <<<"$body" > $ck/manifest.tmp; sync $ck/manifest.tmp
  mv $ck/manifest.tmp $ck/manifest.json; sync $ck
  ln -sfn ../ckpt/$(basename $ck) $W/id/$ID
}

cmd_checkpoint() {
  local n=$1 stop=${2:-} vol nonce ck snap t0 t1 t2 t3 t4 t5
  alive $n || die "$n is not running"; vol=$(rec $n volume)
  nonce=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n'); ck=$W/ckpt/$nonce; snap=ck-$n-$nonce; mkdir -p $ck
  # The intent names what this checkpoint will make, so a later start can remove exactly that.
  jq -n --arg i $n --arg s $snap --arg v $vol '{instance:$i,snapshot:$s,volume:$v}' > $ck/intent.json; sync $ck/intent.json
  t0=$(ms); api $n pause || die "pause failed"
  t1=$(ms)
  if [ "${MVN_PARALLEL:-}" = 1 ]; then      # both at once: they do not depend on each other, only on the pause
    lvcreate -q -s $VG/$vol -n $snap >/dev/null 2>&1 9>&- & local lp=$!
    api $n snapshot file://$ck || { wait $lp; api $n resume; die "memory image failed; recover removes what is left"; }
    t2=$(ms); wait $lp || { api $n resume; die "thin snapshot failed; recover removes what is left"; }
  else
    api $n snapshot file://$ck || { api $n resume; rm -rf $ck; die "memory image failed"; }
    t2=$(ms); crash after-memory
    lvcreate -q -s $VG/$vol -n $snap >/dev/null || { api $n resume; die "thin snapshot failed; recover removes what is left"; }
  fi
  t3=$(ms); crash after-snapshot
  if [ "$stop" = --stop ]; then cmd_stop $n >/dev/null; else api $n resume || die "resume failed"; fi
  t4=$(ms)
  commit_manifest $ck $n $snap ""; t5=$(ms)
  echo "identity=$ID instance=$n paused_at_ms=$t0 pause_ms=$((t4-t0)) pause_call_ms=$((t1-t0)) image_ms=$((t2-t1)) snapshot_ms=$((t3-t2)) resume_ms=$((t4-t3)) manifest_ms=$((t5-t4))"
}

# Find the checkpoint ID names and check everything that does not need the volume: the manifest hashes to the identity
# asked for, the runtime build is the one that wrote the image, and the image files are the ones recorded. Sets CK.
load_ckpt() {
  local id=$1 got f v
  CK=$(readlink -f $W/id/$id 2>/dev/null || true)
  if [ -z "$CK" ] || [ ! -d "$CK" ]; then
    [ -d "$W/ckpt/$id" ] && CK=$W/ckpt/$id || refuse "checkpoint: nothing is stored under $id"; fi
  [ -s $CK/manifest.json ] || refuse "manifest: $CK holds $(ls $CK | tr '\n' ' ')but no manifest; that checkpoint was never completed"
  got=$(jq -S -c 'del(.identity)' $CK/manifest.json 2>/dev/null | tr -d '\n' | sha256sum | cut -d' ' -f1)
  [ "$got" = "$id" ] || refuse "manifest: its content hashes to ${got:0:16}, not to the identity asked for (${id:0:16}); it was edited, or is another checkpoint's"
  [ "$(jq -r .runtime.sha256 $CK/manifest.json)" = "$(sha $CH)" ] || refuse "runtime: the image was written by $(jq -r '.runtime.version' $CK/manifest.json) (sha256 $(jq -r '.runtime.sha256[0:16]' $CK/manifest.json)), not by this node's build"
  [ -e "$W/img/$(jq -r .root $CK/manifest.json)" ] || refuse "root image: $(jq -r .root $CK/manifest.json) is not on this node"
  for f in config.json state.json memory-ranges; do
    [ -e $CK/$f ] || refuse "memory image: $f is missing"
    [ "$(stat -c %s $CK/$f)" = "$(jq -r --arg f $f '.memory[$f].size' $CK/manifest.json)" ] || refuse "memory image: $f has another size than the manifest records"
    [ "${MVN_SKIP_IMAGE_HASH:-}" = 1 ] && [ $f = memory-ranges ] && continue
    v=$(jq -r --arg f $f '.memory[$f].verity // empty' $CK/manifest.json)
    if [ -n "$v" ]; then      # a sealed image: the file's fs-verity digest stands for its content
      [ "$(fsverity measure $CK/$f 2>/dev/null | cut -d' ' -f1)" = "$v" ] || refuse "memory image: $f is not the sealed file the manifest records"
      continue; fi
    [ "$(sha $CK/$f)" = "$(jq -r --arg f $f '.memory[$f].sha256' $CK/manifest.json)" ] || refuse "memory image: $f does not hash to what the manifest records"
  done
}

# The snapshot the manifest names still exists, is stamped with this identity, and has not been written.
check_snapshot() {
  local id=$1 snap suuid tmp k
  snap=$(jq -r .volume.snapshot $CK/manifest.json); suuid=$(jq -r .volume.snapshot_uuid $CK/manifest.json)
  [ "$(lvq lv_uuid $POOL)" = "$(jq -r .volume.pool_uuid $CK/manifest.json)" ] || refuse "volume: the manifest's snapshot is in another pool than this node's"
  [ "$(lvq lv_uuid $snap)" = "$suuid" ] || refuse "volume snapshot: $snap (LV $suuid), which the manifest names, no longer exists"
  lv_tags $snap | grep -qx ngid_$id || refuse "volume snapshot: $snap is not stamped with this identity"
  tmp=$(mktemp); mapdump $snap > $tmp
  if ! cmp -s $tmp $CK/volume.map; then
    k=$(diff <(sort $CK/volume.map) <(sort $tmp) | grep -c '^[<>]'); rm -f $tmp
    refuse "volume snapshot: $snap was written after it was taken ($k mapped ranges differ from the manifest's block map)"; fi
  rm -f $tmp; SNAP=$snap
}

# A volume presented for the restore is in exactly the state the manifest records.
check_volume() {
  local lv=$1 tmp k owner inst
  [ "${MVN_UNSAFE_NO_VOLUME_CHECK:-}" = 1 ] && return 0      # the demonstration's control run only
  lv_exists $lv || refuse "volume: $lv does not exist"
  [ "$(lvq pool_lv $lv)" = $POOL ] || refuse "volume: $lv is not in the pool the snapshot is in"
  tmp=$(mktemp); mapdump $lv > $tmp
  if ! cmp -s $tmp $CK/volume.map; then
    k=$(diff <(sort $CK/volume.map) <(sort $tmp) | grep -c '^[<>]'); rm -f $tmp
    owner=$(lv_tags $lv | sed -n 's/^ng_inst_//p'); inst=$(jq -r .instance $CK/manifest.json)
    [ "$owner" = "$inst" ] || refuse "volume: $lv is the volume of instance ${owner:-unknown}, and the image is of instance $inst ($k mapped ranges differ)"
    refuse "volume: $lv has been written since the image was taken ($k mapped ranges differ); start it cold, or restore onto a child of the snapshot"
  fi
  rm -f $tmp
}

cmd_restore() {
  local id=$1 n="" vol="" mode=ondemand t0 t1 t2 t3 d r a; shift
  while [ $# -gt 0 ]; do case $1 in --name) n=$2;; --volume) vol=$2;; --mode) mode=$2;; *) die "restore: $1?";; esac; shift 2; done
  [ -n "$n" ] || die "restore: --name"; alive $n && die "$n is running"
  t0=$(ms); load_ckpt $id
  t1=$(ms); check_snapshot $id
  if [ -n "$vol" ]; then check_volume $vol; t2=$(ms)
  else vol=v-$n; t2=$(ms); lv_exists $vol && die "$vol exists: remove the instance first, or present its volume with --volume"
    lvcreate -q -s -kn $VG/$SNAP -n $vol >/dev/null || die "child of $SNAP failed"; lvchange -q --addtag ng_inst_$n $VG/$vol >/dev/null; fi
  lvchange -q -ay -K $VG/$vol >/dev/null
  # The image holds node paths (the volume's device, the serial log). The hypervisor checks none of them, so the
  # supervisor rewrites them for this instance; the manifest covers the image as written.
  d=$(idir $n); r=$d/restore; mkdir -p $d; rm -rf $r; mkdir $r; netup $n
  jq --arg p /dev/$VG/$vol --arg s $d/serial.log '.disks[1].path=$p | .serial.file=$s' $CK/config.json > $r/config.json
  ln -s $CK/state.json $r/state.json; ln -s $CK/memory-ranges $r/memory-ranges; rm -f $d/api.sock
  t3=$(ms)
  ip netns exec mvn-$n setsid $CH --api-socket $d/api.sock --event-monitor path=$d/events.log \
    --restore source_url=file://$r,resume=true,memory_restore_mode=$mode >$d/vmm.out 2>&1 9>&- &
  write_record $n $! $vol
  a=$(wait_q $n $t3) || die "$n: no answer after restore: $(tail -3 $d/vmm.out)"
  echo "restored=$n identity=$id volume=$vol mode=$mode verify_image_ms=$((t1-t0)) verify_volume_ms=$((t2-t1)) prepare_ms=$((t3-t2)) vmm_to_answer_ms=$a total_ms=$(( $(ms) - t0 ))"
}

cmd_fork() {
  local id=$1 n="" nonce ck snap f; shift; [ "${1:-}" = --name ] && n=$2; [ -n "$n" ] || die "fork: --name"
  local t0; t0=$(ms); load_ckpt $id; check_snapshot $id
  nonce=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n'); ck=$W/ckpt/$nonce; snap=ck-$n-$nonce; mkdir -p $ck
  jq -n --arg i $n --arg s $snap '{instance:$i,snapshot:$s,fork_of:"'$id'"}' > $ck/intent.json; sync $ck/intent.json
  # The fork's own frozen starting state: a child of the parent's snapshot. The image files are shared by hard link.
  lvcreate -q -s $VG/$SNAP -n $snap >/dev/null || die "child of $SNAP failed"
  for f in config.json state.json memory-ranges; do ln $CK/$f $ck/$f; done
  commit_manifest $ck $n $snap $id
  cmp -s $ck/volume.map $CK/volume.map || die "the child's block map differs from its parent's"
  echo "forked_identity=$ID parent=$id fork_ms=$(( $(ms) - t0 ))"
  MVN_SKIP_IMAGE_HASH=1 cmd_restore $ID --name $n       # the same files were hashed a moment ago
}

cmd_recover() {
  local ck inst snap st l
  for ck in $W/ckpt/*/; do ck=${ck%/}; [ -d $ck ] || continue; [ -e $ck/manifest.json ] && continue
    inst=$(jq -r '.instance // empty' $ck/intent.json 2>/dev/null); snap=$(jq -r '.snapshot // empty' $ck/intent.json 2>/dev/null)
    echo "recover: checkpoint $(basename $ck) of instance ${inst:-?} has no manifest; it holds: $(ls $ck | tr '\n' ' ')"
    if [ -n "$inst" ] && [ -z "$(jq -r '.fork_of // empty' $ck/intent.json)" ] && alive $inst; then
      st=$(api $inst info 2>/dev/null | jq -r .state)
      [ "$st" = Paused ] && api $inst resume && echo "recover: resumed $inst, which was left paused"; fi
    if [ -n "$snap" ] && lv_exists $snap; then lvremove -q -f $VG/$snap >/dev/null && echo "recover: removed snapshot $snap"; fi
    rm -rf $ck; echo "recover: removed the partial checkpoint $(basename $ck)"
  done
  for snap in $(lvs --noheadings -o lv_name $VG | tr -d ' ' | grep '^ck-'); do
    grep -qs "\"snapshot\": *\"$snap\"" $W/ckpt/*/manifest.json && continue
    lvremove -q -f $VG/$snap >/dev/null && echo "recover: removed snapshot $snap, which no manifest names"
  done
  for l in $W/id/*; do [ -L "$l" ] && [ ! -e "$l" ] && rm -f "$l"; done
  echo "recover: done"
}

[ "$(id -u)" = 0 ] || die "run as root"
cmd=${1:-}; shift || true
exec 9>$W/lock; flock 9          # one supervisor command at a time; the VMM does not inherit the lock
case $cmd in
  start) cmd_start "$@";; stop) cmd_stop "$@";; rm) cmd_rm "$@";; checkpoint) cmd_checkpoint "$@";;
  restore) cmd_restore "$@";; fork) cmd_fork "$@";; recover) cmd_recover;;
  mapsum) mapdump "$1" | sha256sum | cut -d' ' -f1;;
  freeze) api $1 pause && sleep "$(echo "scale=3; $2/1000" | bc)" && api $1 resume;;
  *) sed -n '2,22p' "$0"; exit 2;;
esac
