#!/bin/bash
# demo.sh: the demonstration of memory image identity, one line per step, PASS or FAIL.
#
#   MICROVM_SSH=<ssh target> ./demo.sh            copy this folder to the test machine and run every step there
#   MICROVM_SSH=<ssh target> ./demo.sh setup      run setup.sh there first (once)
#   MICROVM_SSH=<ssh target> ./demo.sh wipe       remove everything the spike made on the machine, and list what is left
#
# On the machine it runs as root (`demo.sh --on-machine`). Steps 1 to 19 are the demonstration; the rest are numbers.
set -uo pipefail
if [ "${1:-}" != --on-machine ]; then
  : "${MICROVM_SSH:?set MICROVM_SSH to the ssh target of the test machine}"
  here=$(cd "$(dirname "$0")" && pwd)
  ssh "$MICROVM_SSH" 'mkdir -p /var/tmp/microvm-node' && scp -q "$here"/*.sh "$MICROVM_SSH":/var/tmp/microvm-node/ || exit 1
  [ "${1:-}" = setup ] && exec ssh "$MICROVM_SSH" 'sudo bash /var/tmp/microvm-node/setup.sh'
  exec ssh "$MICROVM_SSH" "sudo bash /var/tmp/microvm-node/demo.sh --on-machine ${1:-}"
fi
shift
W=/var/lib/mvn; M="bash $(dirname "$0")/mvn.sh"; OUT=$W/demo; CHR=$W/bin/ch-remote
export PGCONNECT_TIMEOUT=2 PGUSER=postgres PGDATABASE=postgres LVM_SUPPRESS_FD_WARNINGS=1; PATH=$PATH:/usr/lib/postgresql/16/bin
N=0; FAILS=0
q() { local n=$1; shift; ip netns exec mvn-$n psql -qAt -h 10.78.0.2 "$@"; }
agent() { echo "$2" | ip netns exec mvn-$1 socat -t 60 - TCP:10.78.0.2:7000; }
val() { tr ' ' '\n' <<<"$2" | sed -n "s/^$1=//p" | tail -1; }
step() { N=$((N+1)); [ "$1" = PASS ] || FAILS=$((FAILS+1)); printf '%2d %s  %s\n' $N "$1" "$2"; }
verdict() { if [ -z "$BAD" ]; then step PASS "$1"; else step FAIL "$1 [failed:$BAD]"; fi; }
need() { local what=$1; shift; "$@" || BAD="$BAD $what;"; }
# Every VMM process and every logical volume: a refusal must leave this exactly as it was.
world() { echo "$(pgrep -f "$W/bin/cloud-hypervisor --" | sort | tr '\n' ' ')|$(lvs --noheadings -o lv_name,lv_uuid mvn | sort | sha256sum | cut -c1-16)"; }
# refused WHAT PATTERN command...: exit code 3, a message that names the part, and nothing started or made
refused() { local what=$1 pat=$2 before after out rc; shift 2
  before=$(world); out=$("$@" 2>&1); rc=$?; after=$(world)
  if [ $rc = 3 ] && grep -q "REFUSED: $pat" <<<"$out" && [ "$before" = "$after" ]; then
    step PASS "$what. $(grep REFUSED <<<"$out" | cut -c1-230) [exit 3; VMMs and volumes unchanged]"
  else step FAIL "$what: exit $rc, world ${before}=>${after}: $out"; fi; }
stats() { sort -n | awk '{a[NR]=$1} END{if(NR==0){print "none";exit} printf "%d (%d to %d, n=%d)", a[int((NR+1)/2)], a[1], a[NR], NR}'; }
content() { local lv=$1 act=0 h; [ -e /dev/mvn/$lv ] || { lvchange -q -ay -K mvn/$lv >/dev/null; act=1; }
  h=$(dd if=/dev/mvn/$lv bs=4M iflag=direct status=none | sha256sum | cut -c1-16); [ $act = 1 ] && lvchange -q -an mvn/$lv >/dev/null; echo $h; }
INV="select (select sum(abalance) from pgbench_accounts)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select sum(bbalance) from pgbench_branches) and (select sum(bbalance) from pgbench_branches)=(select coalesce(sum(delta),0) from pgbench_history)"
# writer NAME WHO FILE: one row per transaction, each in its own connection; logs "epoch_ms id" for each acknowledged commit
writer() { local n=$1 who=$2 f=$3 id; : > $f
  while [ -e $f.run ]; do id=$(q $n -c "insert into w(who) values ('$who') returning id" 2>/dev/null) && [ -n "$id" ] && echo "$(date +%s%3N) $id" >> $f; done; }
# acked_in NAME FILE BEFORE_MS: how many of the commits acknowledged before BEFORE_MS the instance holds, as "held/acknowledged"
acked_in() { local ids n; ids=$(awk -v p=$3 '$1<p{printf "%s%s",s,$2; s=","}' $2); n=$(awk -v p=$3 '$1<p' $2 | wc -l)
  echo "$(q $1 -c "select count(*) from w where id = any('{$ids}')")/$n"; }

clean() {
  local d
  for d in $W/inst/*/; do [ -d "$d" ] && $M rm "$(basename $d)" >/dev/null 2>&1; done
  pkill -9 -f "$W/bin/cloud-hypervisor --" 2>/dev/null
  for d in $(ip netns list | awk '/^mvn-/{print $1}'); do ip netns del $d; done
  for d in $(lvs --noheadings -o lv_name mvn 2>/dev/null | tr -d ' ' | grep -E '^(ck-|v-)'); do lvremove -q -f mvn/$d >/dev/null; done
  rm -rf $W/ckpt/* $W/id/* $W/inst/* $OUT; mkdir -p $OUT
}

if [ "${1:-}" = wipe ]; then
  clean; mountpoint -q /mnt/mvn-x && umount /mnt/mvn-x
  dmsetup remove rawthin 2>/dev/null; dmsetup remove rawpool 2>/dev/null
  vgremove -q -f mvn >/dev/null 2>&1; pvremove -q ${MVN_DISK:-/dev/sdb} >/dev/null 2>&1; rm -rf $W /var/tmp/microvm-node /var/tmp/microvm-node-out /mnt/mvn-x
  echo "left: processes: $(pgrep -fc cloud-hypervisor); device-mapper: $(dmsetup ls | tr '\n' ' '); namespaces: $(ip netns list | tr '\n' ' '); volume groups: $(vgs --noheadings -o vg_name 2>/dev/null | tr -d ' \n'); mounts: $(mount | grep -c mvn)"
  exit 0
fi

clean
# The gold volume: Postgres initialised, pgbench at scale 10, and the table the writer uses. Instances start as its children.
if ! lvs mvn/gold >/dev/null 2>&1; then
  $M start G >/dev/null || exit 1
  ip netns exec mvn-G pgbench -i -q -s 10 -h 10.78.0.2 >/dev/null 2>&1
  q G -c "create table w(id bigserial primary key, who text, t timestamptz default now())" -c checkpoint
  $M stop G --clean >/dev/null; lvrename -q mvn v-G gold >/dev/null; lvchange -q --deltag ng_inst_G mvn/gold >/dev/null; $M rm G >/dev/null
fi

# An instance boots cold on a child of the gold volume.
out=$($M start A --from gold 2>&1); BAD=""
need "Postgres answers" [ "$(q A -c 'select 1')" = 1 ]
verdict "instance A boots cold on a thin volume passed in as a block device: Postgres answers after $(val boot_ms "$out") ms"

# A checkpoint under write load restores with every acknowledged commit.
touch $OUT/acks.run; writer A a $OUT/acks & wpid=$!
ip netns exec mvn-A pgbench -n -c 4 -j 2 -T 12 -h 10.78.0.2 >$OUT/pgb2.log 2>&1 & ppid=$!
sleep 7; out=$($M checkpoint A 2>&1); C1=$(val identity "$out"); P1=$(val paused_at_ms "$out"); sleep 3
rm -f $OUT/acks.run; wait $wpid $ppid
BAD=""; need "checkpoint" [ ${#C1} = 64 ]
rout=$($M restore $C1 --name R 2>&1); a1=$(acked_in R $OUT/acks $P1)
need "restore" [ -n "$(val restored "$rout")" ]
need "every commit acknowledged before the pause is in the restored instance" [ "${a1%/*}" = "${a1#*/}" ]
need "pgbench invariant after restore" [ "$(q R -c "$INV")" = t ]
am=$(ip netns exec mvn-R pg_amcheck -h 10.78.0.2 --install-missing -a 2>&1 | grep -vc '^$'); need "pg_amcheck clean" [ "$am" = 0 ]
$M stop R --clean >/dev/null; $M start R >/dev/null 2>&1; a2=$(acked_in R $OUT/acks $P1)
need "the same after a clean stop and a cold boot on the restored volume" [ "$a2" = "$a1" ]
need "pgbench invariant after the cold boot" [ "$(q R -c "$INV")" = t ]
a3=$(acked_in A $OUT/acks 9999999999999); need "the instance that kept running holds every acknowledged commit" [ "${a3%/*}" = "${a3#*/}" ]
$M rm R >/dev/null
verdict "checkpoint under write load (pause $(val pause_ms "$out") ms), restored on a child of its snapshot: $a1 commits acknowledged before the pause are present, $a2 after a cold boot on that volume, pgbench invariant holds, pg_amcheck clean; the running instance holds $a3"

# Sleep, and wake on the instance's own volume, which nothing wrote in between.
rows=$(q A -c "select count(*) from w"); out=$($M checkpoint A --stop 2>&1); C2=$(val identity "$out")
S2=$(jq -r .volume.snapshot $W/id/$C2/manifest.json); BAD=""
h_head=$(content v-A); h_snap=$(content $S2)
need "content of volume and snapshot equal" [ "$h_head" = "$h_snap" ]
need "block maps equal" [ "$($M mapsum v-A)" = "$(jq -r .volume.map_sha256 $W/id/$C2/manifest.json)" ]
wout=$($M restore $C2 --name A --volume v-A 2>&1); need "wake" [ -n "$(val restored "$wout")" ]
need "rows kept" [ "$(q A -c "select count(*) from w")" = "$rows" ]
verdict "a sleeping instance wakes on its own unchanged volume: block map equals the manifest's, and a full read agrees (SHA-256 $h_head both); $rows rows; first answer $(val total_ms "$wout") ms after the request"

# The earlier spike's failure: the old image over the volume that moved on.
q A -c "insert into w(who) select 'late' from generate_series(1,100)" -c checkpoint >/dev/null
late=$(q A -c "select count(*) from w where who='late'"); $M stop A --clean >/dev/null
h_now=$(content v-A)
refused "old memory image over the volume that moved on (100 rows committed since; full read now $h_now, was $h_head)" "volume: v-A has been written" $M restore $C2 --name A --volume v-A
$M start A >/dev/null 2>&1; BAD=""
need "the 100 later rows survive a cold start" [ "$(q A -c "select count(*) from w where who='late'")" = "$late" ]
verdict "the refused instance starts cold instead and holds the $late rows a resume would have lost"

# Control: the same restore with the volume check switched off, on a copy of the moved-on volume, is the earlier spike's loss.
lvcreate -q -s -kn mvn/v-A -n v-U >/dev/null; lvchange -q --addtag ng_inst_U mvn/v-U >/dev/null
uout=$(MVN_UNSAFE_NO_VOLUME_CHECK=1 $M restore $C2 --name U --volume v-U 2>&1); BAD=""
ulate=$(q U -c "select count(*) from w where who='late'"); urows=$(q U -c "select count(*) from w")
need "the control restore ran" [ -n "$(val restored "$uout")" ]
need "the control shows none of the later rows" [ "$ulate" = 0 ]
q U -c "insert into w(who) select 'ghost' from generate_series(1,5)" -c checkpoint >$OUT/control.out 2>&1
uerr=$(grep -c 'ERROR\|FATAL\|PANIC' $OUT/control.out); umsg=$(grep -m1 'ERROR\|FATAL\|PANIC' $OUT/control.out | cut -c1-160)
$M stop U --clean >/dev/null; $M start U >/dev/null 2>&1; ucold=$(q U -c "select count(*) from w where who='late'" 2>&1 | tail -1); ughost=$(q U -c "select count(*) from w where who='ghost'" 2>&1 | tail -1)
$M rm U >/dev/null
verdict "control, check switched off: the same image over a copy of the moved-on volume starts, answers with $urows rows and $ulate of the $late later ones, and takes 5 inserts and a checkpoint with $uerr errors${umsg:+ ($umsg)}; after a clean stop and a cold boot it holds $ucold of the $late and $ughost of the 5"

# An image over another instance's volume.
$M start B --from gold >/dev/null 2>&1; $M stop B --clean >/dev/null
refused "image of A over another instance's volume" "volume: v-B is the volume of instance B" $M restore $C2 --name X --volume v-B
$M rm B >/dev/null

# An image over a snapshot that was written after it was taken: mounted once on the node, nothing more.
mkdir -p /mnt/mvn-x; lvchange -q -ay -K mvn/$S2 >/dev/null; mount /dev/mvn/$S2 /mnt/mvn-x && umount /mnt/mvn-x; lvchange -q -an mvn/$S2 >/dev/null
refused "image over its snapshot after the snapshot was mounted read-write once" "volume snapshot: $S2 was written after" $M restore $C2 --name X

# A manifest edited by hand, to name the block map of the volume that moved on.
cp $W/id/$C1/manifest.json $OUT/manifest.keep; nowmap=$($M mapsum v-A)
jq --arg m $nowmap '.volume.map_sha256=$m' $OUT/manifest.keep > $W/id/$C1/manifest.json
refused "manifest edited by hand (block map changed to the current volume's)" "manifest: its content hashes" $M restore $C1 --name X --volume v-A
# ... and edited by someone who also recomputes the identity and asks for the new one: the snapshot's stamp disagrees.
NEW=$(jq -S -c 'del(.identity)' $W/id/$C1/manifest.json | tr -d '\n' | sha256sum | cut -d' ' -f1)
jq --arg i $NEW '.identity=$i' $W/id/$C1/manifest.json > $OUT/m.tmp; cp $OUT/m.tmp $W/id/$C1/manifest.json; ln -sfn "$(readlink $W/id/$C1)" $W/id/$NEW
refused "manifest edited and its identity recomputed" "volume snapshot: .* is not stamped with this identity" $M restore $NEW --name X --volume v-A
rm -f $W/id/$NEW; cp $OUT/manifest.keep $W/id/$C1/manifest.json

# The snapshot deleted.
lvremove -q -f mvn/$S2 >/dev/null
refused "image whose snapshot was deleted" "volume snapshot: $S2 .* no longer exists" $M restore $C2 --name X

# A fork: both sides write, neither sees the other's writes, and the parent's checkpoint still restores.
fout=$($M fork $C1 --name F 2>&1); CF=$(val forked_identity "$fout"); BAD=""
need "fork runs" [ -n "$(val restored "$fout")" ]
need "the fork has its own identity, with the parent recorded" [ "$CF" != "$C1" -a "$(jq -r .parent $W/id/$CF/manifest.json 2>/dev/null)" = "$C1" ]
af=$(acked_in F $OUT/acks $P1); need "the fork holds the checkpoint's commits" [ "${af%/*}" = "${af#*/}" ]
need "the fork has none of the parent's later rows" [ "$(q F -c "select count(*) from w where who='late'")" = 0 ]
sysA=$(q A -c "select system_identifier from pg_control_system()"); sysF=$(q F -c "select system_identifier from pg_control_system()")
tlA=$(q A -c "select substr(pg_walfile_name(pg_current_wal_lsn()),1,8)"); tlF0=$(q F -c "select substr(pg_walfile_name(pg_current_wal_lsn()),1,8)")
# What Postgres needs: a pass through recovery and a promotion, which is the only way it takes a new timeline.
t0=$(date +%s%3N)
agent F 'touch /pg/data/standby.signal; chown postgres /pg/data/standby.signal; su postgres -c "/usr/lib/postgresql/16/bin/pg_ctl -D /pg/data restart -m fast -w -l /tmp/pg.log && /usr/lib/postgresql/16/bin/pg_ctl -D /pg/data promote -w"' >$OUT/promote.log 2>&1
until [ "$(q F -c 'select pg_is_in_recovery()' 2>/dev/null)" = f ]; do sleep 0.05; [ $(( $(date +%s%3N) - t0 )) -gt 30000 ] && break; done; tlms=$(( $(date +%s%3N) - t0 ))
tlF=$(q F -c "select substr(pg_walfile_name(pg_current_wal_lsn()),1,8)")
need "new timeline in the fork" [ "$tlF" != "$tlA" ]
q A -c "insert into w(who) select 'A-after-fork' from generate_series(1,5)" >/dev/null; q F -c "insert into w(who) select 'F' from generate_series(1,5)" >/dev/null
need "both accept writes" [ "$(q A -c "select count(*) from w where who='A-after-fork'")$(q F -c "select count(*) from w where who='F'")" = 55 ]
need "neither sees the other's writes" [ "$(q A -c "select count(*) from w where who='F'")$(q F -c "select count(*) from w where who='A-after-fork'")" = 00 ]
rout=$($M restore $C1 --name R 2>&1); ar=$(acked_in R $OUT/acks $P1)
need "the parent's checkpoint still restores" [ -n "$(val restored "$rout")" -a "${ar%/*}" = "${ar#*/}" ]
$M rm R >/dev/null
verdict "fork of A's checkpoint runs as F on a copy-on-write child (identity ${CF:0:12}, parent ${C1:0:12}; fork to first answer $(( $(val fork_ms "$fout") + $(val total_ms "$fout") )) ms); both write, neither sees the other's rows; system identifier the same ($([ "$sysA" = "$sysF" ] && echo yes || echo no)); timeline A $tlA, F $tlF0 then $tlF after a restart into recovery and a promotion ($tlms ms); the parent's checkpoint restores again with $ar"

# The supervisor is killed inside the pause, at two points.
crashcase() { local point=$1 what=$2 wantsnap=$3 before part left snaps st rc rec
  before=$(ls $W/ckpt); rc=$(bash -c "MVN_CRASH=$point $M checkpoint A >/dev/null 2>&1; echo \$?" 2>/dev/null)
  part=$(comm -13 <(echo "$before") <(ls $W/ckpt)); left=$(ls $W/ckpt/$part | tr '\n' ' '); snaps=$(lvs --noheadings -o lv_name mvn | grep -c "ck-A-$part")
  st=$($CHR --api-socket $W/inst/A/api.sock info | jq -r .state); BAD=""
  need "supervisor died by SIGKILL" [ $rc = 137 ]
  need "guest left paused" [ "$st" = Paused ]
  need "no manifest" [ ! -e $W/ckpt/$part/manifest.json ]
  need "snapshot count $wantsnap" [ "$snaps" = "$wantsnap" ]
  verdict "supervisor killed $what: left behind are a paused guest, the files [ $left] and $snaps snapshot(s), and no manifest"
  refused "restore of what the kill left" "manifest: .* never completed" $M restore $part --name X
  rec=$($M recover 2>&1); BAD=""
  need "recover resumed the guest" grep -q "resumed A" <<<"$rec"
  need "guest running" [ "$($CHR --api-socket $W/inst/A/api.sock info | jq -r .state)" = Running ]
  need "partial checkpoint removed" [ ! -e $W/ckpt/$part ]
  need "snapshot removed" [ "$(lvs --noheadings -o lv_name mvn | grep -c "ck-A-$part")" = 0 ]
  need "guest takes a write" [ -n "$(q A -c "insert into w(who) values ('after-$point') returning id")" ]
  verdict "the next start (recover) resumes the guest, removes the partial image$([ $wantsnap = 1 ] && echo ' and its snapshot'), and the guest takes writes again"
}
crashcase after-memory "between the memory image and the volume snapshot" 0
crashcase after-snapshot "between the volume snapshot and the manifest" 1
out=$($M checkpoint A 2>&1); C3=$(val identity "$out"); rout=$($M restore $C3 --name R 2>&1); BAD=""
need "a checkpoint after the crashes restores" [ -n "$(val restored "$rout")" ]; $M rm R >/dev/null
verdict "after both kills a new checkpoint of A completes and restores"
[ "${1:-}" = steps ] && { clean; echo "$FAILS failed"; exit $FAILS; }

# Numbers: the pause of a checkpoint at 1 GiB of guest memory, under pgbench read-write.
ip netns exec mvn-A pgbench -n -c 4 -j 2 -T 40 -h 10.78.0.2 >/dev/null 2>&1 & ppid=$!
sleep 5; : > $OUT/ck.txt
for i in 1 2 3 4 5; do $M checkpoint A 2>&1 | grep identity= >> $OUT/ck.txt; sleep 3; done; wait $ppid
col() { while read -r l; do val $1 "$l"; done < $2; }
step PASS "checkpoint of a 1 GiB guest under pgbench, ms, median (range): pause $(col pause_ms $OUT/ck.txt | stats); of which memory image $(col image_ms $OUT/ck.txt | stats), thin snapshot through LVM $(col snapshot_ms $OUT/ck.txt | stats), pause and resume calls $(col pause_call_ms $OUT/ck.txt | stats) and $(col resume_ms $OUT/ck.txt | stats); manifest after the resume (hashing 1 GiB, block map, stamp, fsync) $(col manifest_ms $OUT/ck.txt | stats)"

: > $OUT/ckp.txt; ip netns exec mvn-A pgbench -n -c 4 -j 2 -T 24 -h 10.78.0.2 >/dev/null 2>&1 & ppid=$!
sleep 3; for i in 1 2 3 4 5; do MVN_PARALLEL=1 $M checkpoint A 2>&1 | grep identity= >> $OUT/ckp.txt; sleep 3; done; wait $ppid
step PASS "the same with the memory image and the thin snapshot started together inside the pause, ms: pause $(col pause_ms $OUT/ckp.txt | stats)"

# Numbers: restore to first answer, on a new child of the snapshot, by memory mode; and a wake on the unchanged volume.
CK=$(val identity "$(tail -1 $OUT/ck.txt)")
for mode in ondemand copy copyonwrite; do : > $OUT/rs-$mode.txt
  for i in 1 2 3; do $M restore $CK --name R --mode $mode 2>&1 | grep restored= >> $OUT/rs-$mode.txt; $M rm R >/dev/null; done
  step PASS "restore to first answer, $mode, ms: total $(col total_ms $OUT/rs-$mode.txt | stats) = check image $(col verify_image_ms $OUT/rs-$mode.txt | stats) + check snapshot $(col verify_volume_ms $OUT/rs-$mode.txt | stats) + make child volume $(col prepare_ms $OUT/rs-$mode.txt | stats) + VMM start to answer $(col vmm_to_answer_ms $OUT/rs-$mode.txt | stats)"
done
id=$(val identity "$(MVN_VERITY=1 $M checkpoint A 2>&1 | grep identity=)"); : > $OUT/rs-sealed.txt
for i in 1 2 3; do $M restore $id --name R --mode ondemand 2>&1 | grep restored= >> $OUT/rs-sealed.txt; $M rm R >/dev/null; done
step PASS "restore to first answer, ondemand, from an image sealed with fs-verity (digest compared, bytes checked by the kernel as they are read), ms: total $(col total_ms $OUT/rs-sealed.txt | stats) = check image $(col verify_image_ms $OUT/rs-sealed.txt | stats) + check snapshot $(col verify_volume_ms $OUT/rs-sealed.txt | stats) + make child volume $(col prepare_ms $OUT/rs-sealed.txt | stats) + VMM start to answer $(col vmm_to_answer_ms $OUT/rs-sealed.txt | stats)"
: > $OUT/wake.txt
: > $OUT/again.txt
for i in 1 2 3; do t0=$(date +%s%3N); tries=0
  # A guest restored on demand refuses a memory image until all its memory has been fetched: retry until it takes one.
  until tt=$(date +%s%3N); id=$(val identity "$($M checkpoint A --stop 2>&1 | grep identity=)"); [ -n "$id" ]; do tries=$((tries+1)); [ $tries -gt 100 ] && break; sleep 0.1; done
  [ $i -gt 1 ] && echo "$(( tt - t0 )) $tries" >> $OUT/again.txt
  $M restore $id --name A --volume v-A 2>&1 | grep restored= >> $OUT/wake.txt; done
$M recover >/dev/null 2>&1
step PASS "wake on the unchanged volume (no child made), ondemand, ms: total $(col total_ms $OUT/wake.txt | stats) = check image $(col verify_image_ms $OUT/wake.txt | stats) + check snapshot and volume $(col verify_volume_ms $OUT/wake.txt | stats) + prepare $(col prepare_ms $OUT/wake.txt | stats) + VMM start to answer $(col vmm_to_answer_ms $OUT/wake.txt | stats); a checkpoint asked for right after such a wake was refused by the hypervisor (on-demand restore still in progress) $(awk '{printf "%s times, until %s ms after the wake; ", $2, $1}' $OUT/again.txt)then taken"

# Numbers: what the thin snapshot costs in time and space, and what the block map check costs.
d0=$(lvs --noheadings -o data_percent mvn/pool | tr -d ' '); t0=$(date +%s%N); for i in 1 2 3 4 5; do lvcreate -q -s mvn/v-A -n ck-t$i >/dev/null 2>&1; done; t1=$(date +%s%N)
d1=$(lvs --noheadings -o data_percent mvn/pool | tr -d ' '); for i in 1 2 3 4 5; do lvremove -q -f mvn/ck-t$i >/dev/null; done
t2=$(date +%s%N); for i in 1 2 3 4 5; do $M mapsum v-A >/dev/null; done; t3=$(date +%s%N)
t4=$(date +%s%N); for i in 1 2 3 4 5; do lvs --noheadings -o thin_id mvn/v-A >/dev/null; done; t5=$(date +%s%N)
step PASS "thin snapshot through lvcreate: $(( (t1-t0)/5000000 )) ms each (5 in a row, guest running); pool data use ${d0}% before and ${d1}% after 5 snapshots; block map digest of the volume ($(bash $(dirname "$0")/mvn.sh mapsum v-A >/dev/null; lvs --noheadings -o data_percent mvn/v-A | tr -d ' ')% of 4 GiB mapped): $(( (t3-t2)/5000000 )) ms each, of which one lvs call is $(( (t5-t4)/5000000 )) ms"

# Numbers: small-write throughput before a snapshot and in the first seconds after it, and the same around a
# pause of the same length with no snapshot, to tell the snapshot's cost from the pause's.
tpsrep() { awk -v a=$2 -v b=$3 '/^progress:/{t=$2*1000; if(t<=a && t>a-8000){s+=$4;n++} if(t-1000>=b && k<10){k++; as+=$4; after=after" "int($4)}} END{printf "%d a second in the 8 s before, %d in the %d whole seconds after the resume (%d%%):%s", s/n, as/k, k, 100*(as/k)/(s/n), after}' $1; }
sleep 5
ps0=$(date +%s%3N); ip netns exec mvn-A pgbench -n -c 4 -j 2 -T 26 -P 1 -h 10.78.0.2 >$OUT/pgb15.log 2>&1 & ppid=$!
sleep 14; out=$($M checkpoint A 2>&1); wait $ppid
pa=$(( $(val paused_at_ms "$out") - ps0 )); pe=$(( pa + $(val pause_ms "$out") ))
step PASS "pgbench read-write, 4 clients, around a checkpoint (pause $(val pause_ms "$out") ms): $(tpsrep $OUT/pgb15.log $pa $pe)"
sleep 5
ps0=$(date +%s%3N); ip netns exec mvn-A pgbench -n -c 4 -j 2 -T 26 -P 1 -h 10.78.0.2 >$OUT/pgb15c.log 2>&1 & ppid=$!
sleep 14; pa=$(( $(date +%s%3N) - ps0 )); $M freeze A $(val pause_ms "$out"); pe=$(( $(date +%s%3N) - ps0 )); wait $ppid
step PASS "control, the same pause with no image and no snapshot: $(tpsrep $OUT/pgb15c.log $pa $pe)"
cp -r $OUT /var/tmp/microvm-node-out 2>/dev/null
clean
echo "$FAILS failed"; exit $FAILS
