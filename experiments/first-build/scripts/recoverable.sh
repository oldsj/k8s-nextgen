#!/usr/bin/env bash
# Recoverable (plans/recoverable.md): a fresh store that keeps its machine's data. Slice A1 is
# here: the node labels its volumes, a fresh store finds them, the node makes no empty volume
# beside labelled data, and adopts a volume by name only with leave and only when every check
# passes. So are A2 and C1a, on the node's own store: install.sh fresh keeps the secrets root
# key, puts the old sealed file beside the new store as secrets.adopt and adopts each secret at
# the version that ran (1.7, 1.8), and the writer signs in to Postgres again with the adopted
# password (1.9). scripts/recoverable-secrets.sh is the same adoption on the laptop alone.
#
#   . ../local.env; export STAGE4_VM; scripts/recoverable.sh   # on the laptop: build, then run inside STAGE4_VM
#
# Inside, as root, on a Linux machine with runsc and systemd that is not marked live and has
# no installation. It brings up the test bed (scripts/home-trial/testbed.sh) for its volume
# group on a loop file, unless the group is already there, and takes it down again at the end.
# It installs with scripts/home-trial/install.sh, and at the end removes the installation, the
# stores it set aside, the logical volumes it made and the test bed it brought up, pass or fail.
#
# First life: pg, its dump workload and the writer from examples/postgres, on two Pinned
# volumes. Then install.sh fresh sets the store aside and installs a new one, and the
# declarations are applied again. Without leave the node adopts nothing and makes nothing; with
# leave for home/pg-data it refuses while the volume is mounted, refuses a filesystem that is
# not the labelled one, and then adopts it, and the rows are there. pg-dumps, named by no
# leave, and then the same volume with a second logical volume of its label, are left exactly
# as they were.
#
# In the first life the database's password pg is generated, and then generated again with
# --stage: version 2 is staged and nothing runs it, so version 1 is the one that runs, and the
# one fresh must adopt. The second life applies examples/postgres; fresh has already declared
# the tenant and adopted pg, so nothing sets or generates a password. The rows are read through
# the database's socket on the node (1.5), and then the writer is applied again and signs in
# over TCP with the adopted password (1.9).
#
# Then a third life from what fresh finds when the old server does not answer (1.10). The
# machine is marked live (/etc/nextgen/live, made by this script and removed at the end), an
# extra line is in server.env, and an unlabelled volume is beside the labelled ones. fresh
# refuses the live machine without --allow-live; with it, it refuses the unlabelled volume,
# naming it, and moves nothing; with --allow-unlabelled too it goes on from the node's labels
# alone, adopts pg at the highest version held and says so, keeps the live marker and carries
# the extra line. The declarations are applied again and the writer goes on.
#
# Images. install.sh fresh moves the first store's image cache into the second store, so the
# Postgres image is pulled once a run. RECOVERABLE_IMAGES, a folder on the machine holding an OCI layout as the
# agent's image cache keeps one (as scripts/node-link.sh and home3-postgres.sh use), is
# copied into the first store's cache too, and only read: with it nothing is pulled, which
# matters under a registry's pull limit.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
skip() {
	say "SKIP recoverable: $*"
	exit 0
}

if [ "${RECOVERABLE_INSIDE:-0}" != 1 ] && ! { [ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ]; }; then
	command -v orb >/dev/null 2>&1 || skip "no orb, and this is not a Linux machine run as root"
	VM=${STAGE4_VM:-}
	[ -n "$VM" ] || skip "STAGE4_VM is not set (export it from experiments/local.env)"
	case $VM in nextgen-*) ;; *) say "FAIL: STAGE4_VM must start with nextgen-" >&2; exit 1 ;; esac
	st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
	[ "$st" = running ] || skip "the machine named by STAGE4_VM is ${st:-not there}; this script does not start it"
	case $(orb -m "$VM" uname -m) in aarch64 | arm64) ARCH=arm64 ;; x86_64 | amd64) ARCH=amd64 ;; *) skip "neither arm64 nor amd64" ;; esac
	# A new name each run: the machine sees the laptop's folder through a share that can serve
	# a file rebuilt in place as it was before. The machine checks the hash of its copy.
	BINL=$ROOT/bin/nextgen-recoverable-linux-$ARCH-$$
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; rm -f "$BINL"; exit 1; }
	SUM=$(shasum -a 256 "$BINL" | cut -d' ' -f1)
	say "running inside the machine named by STAGE4_VM"
	orb -m "$VM" -u root env RECOVERABLE_INSIDE=1 NEXTGEN="$BINL" NEXTGEN_SHA256="$SUM" TMPDIR=/var/tmp RECOVERABLE_IMAGES="${RECOVERABLE_IMAGES:-}" bash "$ROOT/scripts/recoverable.sh"
	rc=$?
	rm -f "$BINL"
	exit $rc
fi

# ---- Linux, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live; recoverable does not run here" >&2; exit 1; }
command -v runsc >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1 || { say "FAIL: needs runsc and systemd" >&2; exit 1; }
for f in /etc/systemd/system/nextgen-server.service /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen; do
	[ -e "$f" ] && { say "FAIL: $f exists: this machine has an installation, and recoverable does not run over one" >&2; exit 1; }
done
BIN=${NEXTGEN:-}
[ -n "$BIN" ] && [ -x "$BIN" ] || { say "FAIL: NEXTGEN must name the Linux binary" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/recoverable.XXXXXX")
TB=$ROOT/scripts/home-trial/testbed.sh
INSTALL=$ROOT/scripts/home-trial/install.sh
EX=$ROOT/examples/postgres
A=/var/lib/nextgen/agent
T=home
NODE=node-1
STEP="" PASSED=0 TBOURS=0 VG=ngtestbed LVS0="" OUT="" LIVEOURS=0
# The stores install.sh fresh sets aside are this run's to remove: those not there at the start.
olds() { ls -d /var/lib/nextgen.old-* /etc/nextgen.old-* /var/lib/nextgen-raise* 2>/dev/null; }
OLD0=$(olds)
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
ours() { lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ' | grep '^ngv-' | grep -vxF -e "${LVS0:-none}"; }
cleanup() {
	say ""
	umount "$WORK/held" 2>/dev/null
	# The live marker of step 1.10 is this run's; remove refuses under it.
	[ "$LIVEOURS" = 1 ] && rm -f /etc/nextgen/live
	say "cleaning up: $(bash "$INSTALL" remove --purge 2>&1 | tail -1)"
	for d in $(olds | grep -vxF -e "${OLD0:-none}"); do rm -rf --one-file-system "$d" && say "removed the store this run set aside at $d"; done
	for lv in $(ours); do lvremove -qq -y "$VG/$lv" >/dev/null 2>&1 || say "could not remove $VG/$lv"; done
	if [ "$TBOURS" = 1 ]; then bash "$TB" down >/dev/null 2>&1 && say "the test bed is down" || say "testbed.sh down failed"; fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
# The binary is copied once: a file the laptop has just built in a shared folder can be
# unreadable inside the machine for a moment. With NEXTGEN_SHA256, the copy must have it.
for _ in 1 2 3 4 5 6 7 8 9 10; do
	cp "$BIN" "$WORK/nextgen" 2>/dev/null && { [ -z "${NEXTGEN_SHA256:-}" ] || [ "$(sha256sum "$WORK/nextgen" | cut -d' ' -f1)" = "$NEXTGEN_SHA256" ]; } && break
	rm -f "$WORK/nextgen"
	sleep 1
done
[ -x "$WORK/nextgen" ] || fail "cannot copy $BIN${NEXTGEN_SHA256:+ with the hash $NEXTGEN_SHA256}"
BIN=$WORK/nextgen
nx() { OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token 2>/dev/null) "$BIN" "$@" --server http://127.0.0.1:7600 2>&1); }
vf() { nx view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
ready() { # ready NAME SECS
	local i=0
	until [ "$(vf "$1" ready)" = ready ]; do
		i=$((i + 1))
		[ $i -ge "$2" ] && { nx view workload "$1" --tenant $T; fail "$1 not ready in $2 s: $(say "$OUT" | tail -6)"; }
		sleep 1
	done
}
sql() { runsc --root /run/nextgen/runsc exec "$(eid pg)" psql -U postgres -d app -Atc "$1" 2>&1; }
acked() { sed -n 's/^ack //p' "$1" 2>/dev/null | tail -1; }
# vol NAME: "id" of the tenant's volume NAME in the running store.
vol() { nx get volume "$1" --tenant $T --field id; say "$OUT"; }
# lv ID FIELD: a field of the node's listing of the logical volume of ID ("" if none).
lv() { "$BIN" agent volumes --volume-group "$VG" --json | python3 -I -c 'import json, sys; [print(l[sys.argv[2]]) for l in json.load(sys.stdin) if l["id"] == sys.argv[1]]' "$1" "$2"; }
# entry ID: the node's whole listing of the logical volume of ID, one line, to compare.
entry() { "$BIN" agent volumes --volume-group "$VG" --json | python3 -I -c 'import json, sys; [print(json.dumps(l, sort_keys=True)) for l in json.load(sys.stdin) if l["id"] == sys.argv[1]]' "$1"; }
lvnames() { lvs --noheadings -o lv_name "$VG" | tr -d ' ' | grep '^ngv-' | sort | tr '\n' ' '; }
# agentsaid PATTERN SECS: until the new agent's log has a line matching PATTERN; prints it.
agentsaid() {
	local i=0 l
	until l=$(grep -E -- "$1" "$A/log" 2>/dev/null | tail -1) && [ -n "$l" ]; do
		i=$((i + 1))
		[ $i -ge "$2" ] && return 1
		sleep 1
	done
	say "$l"
}
# seed DIR: a copy of the image cache DIR into the store's, before anything is applied to it.
seed() {
	[ -n "$1" ] && [ -f "$1/index.json" ] || return 0
	cp -a "$1/." /var/lib/nextgen/images/ || fail "copying the image cache $1"
	say "  the image cache: a copy of $1"
}
reinstall() { bash "$INSTALL" install --bin "$BIN" --node "$NODE" --volume-group "$VG" "$@" >"$WORK/install.out" 2>&1 || fail "install.sh install $*: $(tail -5 "$WORK/install.out")"; }

say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1)"
if ! vgs "$VG" >/dev/null 2>&1; then
	TBOURS=1
	bash "$TB" up >"$WORK/tb.env" 2>"$WORK/tb.err" || fail "testbed.sh up: $(tail -3 "$WORK/tb.err")"
fi
LVS0=$(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ')
say "volume group $VG: $(vgs --noheadings --units m -o vg_size,vg_free "$VG" | awk '{ print $1 " in all, " $2 " free" }'); $(lvm version | head -1 | sed 's/^ *//')"

step "1.1 First life"
reinstall
seed "${RECOVERABLE_IMAGES:-}"
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/recoverable.sh"}}]}' $T >"$WORK/tenant.json"
nx apply -f "$WORK/tenant.json" --tenant root || fail "tenant: $OUT"
nx secret generate pg password --tenant $T || fail "secret generate: $OUT"
nx apply -f "$EX/postgres.json" --tenant $T || fail "postgres.json: $OUT"
ready pg 300
ready pg-backup 120
nx apply -f "$EX/writer.json" --tenant $T || fail "writer.json: $OUT"
ready pg-writer 120
WID=$(eid pg-writer)
i=0
until [ "$(acked "$A/exec/$WID/log")" -ge 100 ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 90 ] && fail "the writer acknowledged $(acked "$A/exec/$WID/log") rows in 90 s: $(tail -3 "$A/exec/$WID/log" 2>&1)"; sleep 1; done
# A second version, staged once every workload runs version 1: nothing runs it, so version
# 1 stays the one that runs. (A workload put after it would record the latest, version 2.)
nx secret generate pg password --tenant $T --stage || fail "secret generate --stage: $OUT"
# The values, for hashes and for the check that nothing prints them; never printed here.
PW1=$(nx secret reveal pg password --tenant $T --version 1 && say "$OUT")
PW2=$(nx secret reveal pg password --tenant $T --version 2 && say "$OUT")
[ -n "$PW1" ] && [ -n "$PW2" ] && [ "$PW1" != "$PW2" ] || fail "revealing pg's two versions"
SHA1=$(printf '%s' "$PW1" | sha256sum | cut -c1-64)
IMG0=$(find /var/lib/nextgen/images -type f | wc -l)
say "PASS 1.1 first life: pg, its dump workload and the writer are ready; $(acked "$A/exec/$WID/log") rows acknowledged"

step "1.2 The node's labels against the running store"
"$BIN" agent volumes --volume-group "$VG" | sed 's/^/  node: /'
DATA0=$(vol pg-data) DUMPS0=$(vol pg-dumps)
FS0=$(lv "$DATA0" fs_uuid)
for v in pg-data pg-dumps; do
	id=$(vol $v)
	[ "$(lv "$id" name)" = "$T/$v" ] || fail "the node's ngv-$id is labelled \"$(lv "$id" name)\", not $T/$v"
	[ -n "$(lv "$id" fs_uuid)" ] && [ "$(lv "$id" fs_uuid)" = "$(lv "$id" fs_label)" ] || fail "ngv-$id: filesystem $(lv "$id" fs_uuid), labelled $(lv "$id" fs_label)"
	say "  store: tenant $T, volume $v, identity $id; node: $VG/ngv-$id labelled $(lv "$id" name), filesystem $(lv "$id" fs_uuid), the labelled one"
done
DUMPSENTRY=$(entry "$DUMPS0" | python3 -I -c 'import json, sys; l = json.load(sys.stdin); l["mounted"] = ""; l["open"] = False; print(json.dumps(l, sort_keys=True))')
say "PASS 1.2 the node lists each volume with its label, and each label matches the running store (tenant, name, identity)"

step "1.3 A fresh store, the declarations applied again, no leave"
LVSBEFORE=$(lvnames)
bash "$INSTALL" fresh --bin "$BIN" >"$WORK/fresh.out" 2>&1 || fail "install.sh fresh: $(tail -5 "$WORK/fresh.out")"
sed 's/^/  /' "$WORK/fresh.out"
grep -q "$T/pg-data ($DATA0): .*: agrees" "$WORK/fresh.out" || fail "fresh did not check pg-data against the running store"
grep -q "no execution left" "$WORK/fresh.out" && grep -q "none is open" "$WORK/fresh.out" || fail "fresh did not say every execution stopped and no volume is open"
OLDA=$(sed -n 's/^fresh: moved aside: \/var\/lib\/nextgen -> //p' "$WORK/fresh.out")
LAST=$(acked "$OLDA/agent/exec/$WID/log")
[ -n "$LAST" ] || fail "no acknowledged row in the old store's writer log"
say "  the writer's last acknowledged row before the fresh store: $LAST"
# The image cache went over by a rename: the old store has none, the new one every file.
grep -q "^fresh: the image cache moved to the new store by a rename" "$WORK/fresh.out" || fail "fresh did not move the image cache"
[ ! -e "$OLDA/images" ] && [ "$(find /var/lib/nextgen/images -type f | wc -l)" = "$IMG0" ] || fail "the image cache: $(find /var/lib/nextgen/images -type f | wc -l) files in the new store, $IMG0 in the old; old cache still there: $([ -e "$OLDA/images" ] && echo yes || echo no)"
say "  the image cache moved to the new store: $IMG0 files, none copied"
# fresh declared the tenant and adopted pg; the declarations are applied again as they are.
nx apply -f "$WORK/tenant.json" --tenant root || fail "tenant: $OUT"
nx apply -f "$EX/postgres.json" --tenant $T || fail "postgres.json: $OUT"
DATA1=$(vol pg-data) DUMPS1=$(vol pg-dumps)
[ "$DATA1" != "$DATA0" ] || fail "the fresh store gave pg-data the same identity"
say "  the fresh store's pg-data is $DATA1 (it was $DATA0); pg-dumps is $DUMPS1 (it was $DUMPS0)"
i=0
until nx view workload pg --tenant $T && printf '%s' "$OUT" | grep -q R0112; do i=$((i + 1)); [ $i -ge 240 ] && fail "no R0112 on pg in 240 s: $OUT"; sleep 1; done
say "$OUT" | grep -E 'R0112|the node said' | sed 's/^ */  pg: /'
printf '%s' "$OUT" | grep -q "the logical volume $VG/ngv-$DATA0 is labelled $T/pg-data" || fail "R0112 does not name the labelled volume $VG/ngv-$DATA0"
printf '%s' "$OUT" | grep -q -- "--adopt-volume $T/pg-data" || fail "R0112 does not name the way on: leave to adopt"
[ "$(vf pg ready)" != ready ] || fail "pg is ready on the fresh store with no leave"
[ "$(lvnames)" = "$LVSBEFORE" ] || fail "the logical volumes changed: before [$LVSBEFORE], now [$(lvnames)]"
say "  logical volumes before the fresh store and now, the same: $LVSBEFORE"
say "PASS 1.3 a fresh store with the declarations applied again and no leave to adopt: pg is not started, R0112 names the labelled volume, and no new logical volume was made"

step "1.4 Leave to adopt home/pg-data"
# Refused while mounted: the old volume is mounted read-only beside the agent, standing in
# for an instance of the earlier store still running on it.
mkdir -p "$WORK/held" && mount -o ro "/dev/$VG/ngv-$DATA0" "$WORK/held" || fail "mounting the old volume by hand"
reinstall --adopt-volume $T/pg-data
grep -q "^NEXTGEN_AGENT_FLAGS=--adopt-volume $T/pg-data$" /etc/nextgen/agent.env || fail "install did not write the leave: $(grep AGENT_FLAGS /etc/nextgen/agent.env)"
l=$(agentsaid "volume $T/pg-data .*ngv-$DATA0, labelled $T/pg-data, is mounted at" 60) || fail "the agent did not refuse the mounted volume: $(tail -3 "$A/log")"
say "  refused while mounted: ${l#*: }"
[ -n "$(lv "$DATA0" lv)" ] && [ -z "$(lv "$DATA1" lv)" ] || fail "the mounted volume was renamed"
umount "$WORK/held" || fail "umount"
# Refused with a filesystem that is not the labelled one: the label is changed by hand.
lvchange -q --deltag "nextgen.fs=$FS0" --addtag nextgen.fs=00000000-0000-4000-8000-000000000000 "$VG/ngv-$DATA0" >/dev/null || fail "changing the label"
systemctl restart nextgen-agent
l=$(agentsaid "volume $T/pg-data .*labelled $T/pg-data with filesystem \"00000000-0000-4000-8000-000000000000\", but holds filesystem $FS0" 60) || fail "the agent did not refuse the wrong filesystem: $(tail -3 "$A/log")"
say "  refused with a filesystem that is not the labelled one: ${l#*: }"
[ -n "$(lv "$DATA0" lv)" ] && [ -z "$(lv "$DATA1" lv)" ] || fail "the volume with the wrong label was renamed"
lvchange -q --deltag nextgen.fs=00000000-0000-4000-8000-000000000000 --addtag "nextgen.fs=$FS0" "$VG/ngv-$DATA0" >/dev/null || fail "putting the label back"
systemctl restart nextgen-agent
l=$(agentsaid "volume $T/pg-data \($DATA1\): adopted $VG/ngv-$DATA0 by leave of --adopt-volume: old identity $DATA0, new identity $DATA1, filesystem $FS0" 60) || fail "no adoption in 60 s: $(tail -3 "$A/log")"
say "  the agent: $l"
[ -z "$(lv "$DATA0" lv)" ] && [ "$(lv "$DATA1" lv)" = "ngv-$DATA1" ] || fail "after the adoption: ngv-$DATA0 \"$(lv "$DATA0" lv)\", ngv-$DATA1 \"$(lv "$DATA1" lv)\""
[ "$(lv "$DATA1" was)" = "$DATA0" ] && [ "$(lv "$DATA1" fs_uuid)" = "$FS0" ] || fail "ngv-$DATA1: was \"$(lv "$DATA1" was)\", filesystem $(lv "$DATA1" fs_uuid), want was $DATA0 and filesystem $FS0"
ready pg 400
say "  pg ready, generation $(vf pg instance.generation); $VG/ngv-$DATA1 was $(lv "$DATA1" was), filesystem $(lv "$DATA1" fs_uuid)"
say "PASS 1.4 with leave to adopt home/pg-data: the node adopted it (old identity, new identity, the same filesystem); pg is ready"

step "1.5 The rows"
read -r mx cnt mn n_le < <(sql "select coalesce(max(n),0), count(*), coalesce(min(n),0), count(*) filter (where n <= $LAST) from acks" | tr '|' ' ')
say "  through pg's socket: highest row $mx, $cnt rows, lowest $mn; rows 1 to $LAST present: $n_le"
[ "${mx:-0}" -ge "$LAST" ] 2>/dev/null || fail "the highest row is ${mx:-none}, below the last acknowledged $LAST"
[ "$cnt" = "$mx" ] && [ "$mn" = 1 ] && [ "$n_le" = "$LAST" ] || fail "a gap: $cnt rows from $mn to $mx"
say "PASS 1.5 the rows are there: the highest row is at least the last one acknowledged before the fresh store, with no gap"

step "1.6 A volume named by no leave, and one with two candidates"
# pg-dumps was named by no leave: pg-backup is reported, and its old volume is as it was.
i=0
until nx view workload pg-backup --tenant $T && printf '%s' "$OUT" | grep -q "the logical volume $VG/ngv-$DUMPS0 is labelled $T/pg-dumps"; do
	i=$((i + 1)); [ $i -ge 60 ] && fail "pg-backup's R0112 does not name $VG/ngv-$DUMPS0: $OUT"; sleep 1
done
say "  pg-backup: $(printf '%s\n' "$OUT" | grep 'the node said' | sed 's/^ *//')"
[ "$(entry "$DUMPS0")" = "$DUMPSENTRY" ] || fail "pg-dumps' old volume changed: before $DUMPSENTRY, now $(entry "$DUMPS0")"
[ -z "$(lv "$DUMPS1" lv)" ] || fail "a logical volume was made for the fresh store's pg-dumps"
say "  named by no leave: $VG/ngv-$DUMPS0 as it was (name, label, filesystem, size; not mounted), and nothing made for $DUMPS1"
# A second logical volume labelled home/pg-dumps, as a leftover of an earlier test would be.
X=$(cat /proc/sys/kernel/random/uuid)
# Not zeroed by lvcreate, which then needs the device node at once and on this machine sometimes
# finds udev has not made it yet ("device not cleared"); mkfs writes it after udev settles.
lvcreate -q -y --type linear -Zn -Wn -L 256m -n "ngv-$X" "$VG" >"$WORK/lvcreate.out" 2>&1 && udevadm settle --timeout=5 && mkfs.ext4 -q -m 0 "/dev/$VG/ngv-$X" &&
	lvchange -q --addtag "nextgen.name=$T/pg-dumps" --addtag "nextgen.fs=$(blkid -p -s UUID -o value "/dev/$VG/ngv-$X")" "$VG/ngv-$X" >/dev/null || fail "making the second candidate: $(cat "$WORK/lvcreate.out")"
XENTRY=$(entry "$X")
reinstall --adopt-volume $T/pg-data --adopt-volume $T/pg-dumps
l=$(agentsaid "volume $T/pg-dumps .*2 logical volumes are labelled $T/pg-dumps: " 60) || fail "the agent did not refuse two candidates: $(tail -3 "$A/log")"
say "  refused with two candidates: ${l#*: }"
printf '%s' "$l" | grep -q "$VG/ngv-$DUMPS0" && printf '%s' "$l" | grep -q "$VG/ngv-$X" || fail "the refusal does not name both"
[ "$(entry "$DUMPS0")" = "$DUMPSENTRY" ] && [ "$(entry "$X")" = "$XENTRY" ] || fail "a candidate changed: $(entry "$DUMPS0") / $(entry "$X")"
[ -z "$(lv "$DUMPS1" lv)" ] || fail "a logical volume was made for pg-dumps beside two candidates"
ready pg 60
say "  both candidates as they were, nothing made for $DUMPS1, and pg still ready"
say "PASS 1.6 a volume named by no leave, and one with two candidates, are left exactly as they were"

step "1.7 The fresh store under the kept key, and what the earlier file offers"
grep -q "^fresh: the secrets root key is kept at /etc/nextgen/secrets.key; the old sealed file is beside the new store as secrets.adopt" "$WORK/fresh.out" || fail "fresh did not keep the key and the old file"
cmp -s "$OLDA/server/secrets.sealed" /var/lib/nextgen/server/secrets.adopt || fail "secrets.adopt is not the old store's sealed file"
OLDE=/etc/nextgen.old-${OLDA##*/nextgen.old-}
cmp -s "$OLDE/secrets.key" /etc/nextgen/secrets.key || fail "the root key is not the old store's"
journalctl -u nextgen-server --no-pager -o cat 2>/dev/null | grep "^secrets: " | tail -3 | sed 's/^/  server: /'
journalctl -u nextgen-server --no-pager -o cat 2>/dev/null | grep -q "a new secrets.sealed was made under the kept root key" || fail "the server did not say it made a new sealed file under the kept key"
nx secret adopt --tenant $T --plan || fail "secret adopt --plan: $OUT"
say "$OUT" | sed 's/^/  /'
printf '%s' "$OUT" | grep -q "root/home/pg: versions held 1, 2; takes 2; not adopted: this store has a secret pg already (latest version 1, writer owner), adopted" || fail "the plan does not offer pg's two versions, adopted"
PLAN=$OUT
for v in "$PW1" "$PW2"; do
	case "$PLAN" in *"$v"*) fail "the plan printed a value" ;; esac
	grep -qF -- "$v" "$WORK/fresh.out" && fail "fresh printed a value"
	journalctl -u nextgen-server -u nextgen-agent --no-pager -o cat 2>/dev/null | grep -qF -- "$v" && fail "a value is in the server's or the agent's log"
done
say "  no value in fresh's output, the plan, or the server's and the agent's logs"
say "PASS 1.7 the fresh store started under the kept key and offers the earlier store's secrets by tenant path and name; no value was printed"

step "1.8 pg was adopted at the version that ran"
grep "^fresh: adopted\|^fresh: declared" "$WORK/fresh.out" | sed 's/^/  /'
grep -q "^fresh: adopted root/home/pg, version 1 of the old store (the version that runs)" "$WORK/fresh.out" || fail "fresh did not adopt pg at version 1, the version that ran"
nx secret show pg --tenant $T || fail "secret show: $OUT"
say "$OUT" | grep -E '^  v[0-9]' | sed 's/^/  /'
say "$OUT" | grep -Eq '^  v1  [^ ]+  owner  imported  fields: password' || fail "pg v1 is not imported by owner: $OUT"
say "$OUT" | grep -q '^  v2' && fail "the fresh store has a second version of pg: $OUT"
[ "$(nx secret reveal pg password --tenant $T --version 1 && printf '%s' "$OUT" | sha256sum | cut -c1-64)" = "$SHA1" ] || fail "pg's sha256 is not the old store's version 1's"
say "PASS 1.8 secret pg adopted in home: imported, by the owner; its value's sha256 is the same as before the fresh store"

step "1.9 The writer, applied again, signs in with the adopted password"
nx apply -f "$EX/writer.json" --tenant $T || fail "writer.json: $OUT"
ready pg-writer 120
WID2=$(eid pg-writer)
i=0
until [ "$(acked "$A/exec/$WID2/log")" -ge $((LAST + 20)) ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 90 ] && fail "the writer acknowledged up to $(acked "$A/exec/$WID2/log") in 90 s: $(tail -3 "$A/exec/$WID2/log")"; sleep 1; done
FROM=$(sed -n 's/^writer: from //p' "$A/exec/$WID2/log" | head -1)
FIRST=$(sed -n 's/^ack //p' "$A/exec/$WID2/log" | head -1)
say "  the writer: \"writer: from $FROM\", then ack $FIRST to $(acked "$A/exec/$WID2/log")"
[ "${FROM:-0}" -ge "$LAST" ] 2>/dev/null && [ "$FIRST" = $((FROM + 1)) ] || fail "the writer read $FROM rows and went on from $FIRST; the last acknowledged before the fresh store was $LAST"
read -r mx cnt mn < <(sql "select max(n), count(*), min(n) from acks" | tr '|' ' ')
[ "$cnt" = "$mx" ] && [ "$mn" = 1 ] || fail "a gap: $cnt rows from $mn to $mx"
say "  through pg's socket: rows 1 to $mx, $cnt rows, no gap"
say "PASS 1.9 the app signs in to Postgres over TCP with the adopted password, nobody typed it, and shows the rows"

step "1.10 The old server stopped, an unlabelled volume, a machine marked live"
# The second store's server is stopped, so fresh has the labels alone and the earlier file's
# map of tenants. A logical volume with no label stands for one an earlier build made.
U=$(cat /proc/sys/kernel/random/uuid)
lvcreate -q -y --type linear -Zn -Wn -L 64m -n "ngv-$U" "$VG" >"$WORK/lvcreate.out" 2>&1 || fail "making an unlabelled logical volume: $(cat "$WORK/lvcreate.out")"
printf 'NEXTGEN_RECOVERABLE_MARK=1\n' >>/etc/nextgen/server.env
: >/etc/nextgen/live && LIVEOURS=1
WID2LAST=$(acked "$A/exec/$WID2/log")
systemctl stop nextgen-server
STORE2=$(stat -c %i /var/lib/nextgen/server)
bash "$INSTALL" fresh --bin "$BIN" --adopt-volume $T/pg-data >"$WORK/fresh3.out" 2>&1 && fail "fresh ran on a machine marked live without --allow-live"
grep -q "marks this machine live; fresh stops every execution on it. Give --allow-live" "$WORK/fresh3.out" || fail "fresh's refusal on a live machine: $(tail -2 "$WORK/fresh3.out")"
say "  without --allow-live: $(grep -o 'refusing: .*' "$WORK/fresh3.out")"
bash "$INSTALL" fresh --bin "$BIN" --allow-live --adopt-volume $T/pg-data >"$WORK/fresh3.out" 2>&1 && fail "fresh went on with no old server and no --no-old-server: $(cat "$WORK/fresh3.out")"
grep -q "the old server does not answer at .* give --no-old-server" "$WORK/fresh3.out" || fail "fresh's refusal with no old server: $(tail -2 "$WORK/fresh3.out")"
[ ! -e /var/lib/nextgen-raise ] || fail "the refused fresh left a raise recorded"
say "  without --no-old-server: refused, nothing recorded"
bash "$INSTALL" fresh --bin "$BIN" --allow-live --no-old-server --adopt-volume $T/pg-data >"$WORK/fresh3.out" 2>&1 && fail "fresh carried on past an unlabelled volume: $(cat "$WORK/fresh3.out")"
grep "REFUSED" "$WORK/fresh3.out" | sed 's/^/  /'
grep -q "^  $VG/ngv-$U: REFUSED: unlabelled" "$WORK/fresh3.out" || fail "fresh did not name the unlabelled volume: $(cat "$WORK/fresh3.out")"
[ -d /var/lib/nextgen/server ] && [ "$(stat -c %i /var/lib/nextgen/server)" = "$STORE2" ] && [ -e /etc/nextgen/live ] && [ ! -e /var/lib/nextgen-raise ] || fail "the refused fresh moved or recorded something"
say "  refused, nothing moved, the marker still there"
bash "$INSTALL" fresh --bin "$BIN" --allow-live --no-old-server --allow-unlabelled --adopt-volume $T/pg-data >"$WORK/fresh3.out" 2>&1 || fail "install.sh fresh --allow-live --no-old-server --allow-unlabelled: $(tail -5 "$WORK/fresh3.out")"
grep -E "^fresh: (the old server|adopted|declared|carried|.*marks this machine live)|carried on" "$WORK/fresh3.out" | sed 's/^/  /'
grep -q "^fresh: the old server does not answer, and --no-old-server was given: the labels alone" "$WORK/fresh3.out" || fail "fresh did not say the labels alone are the evidence"
grep -q "^  $VG/ngv-$U: unlabelled: .*carried on, as --allow-unlabelled was given" "$WORK/fresh3.out" || fail "fresh did not name the unlabelled volume it carried on past"
grep -q "^fresh: adopted root/home/pg, version 1 of the old store (the highest held: it may be one that was staged)" "$WORK/fresh3.out" || fail "fresh did not adopt pg at the highest version, named"
[ -e /etc/nextgen/live ] || fail "the live marker is gone"
grep -q '^NEXTGEN_RECOVERABLE_MARK=1$' /etc/nextgen/server.env || fail "server.env's other line was not carried"
nx apply -f "$WORK/tenant.json" --tenant root || fail "tenant: $OUT"
nx apply -f "$EX/postgres.json" --tenant $T || fail "postgres.json: $OUT"
ready pg 400
nx apply -f "$EX/writer.json" --tenant $T || fail "writer.json: $OUT"
ready pg-writer 120
WID3=$(eid pg-writer)
i=0
until [ "$(acked "$A/exec/$WID3/log")" -ge $((WID2LAST + 10)) ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 90 ] && fail "the writer acknowledged up to $(acked "$A/exec/$WID3/log") in 90 s: $(tail -3 "$A/exec/$WID3/log")"; sleep 1; done
say "  the third store: the marker kept, server.env's other line carried; the writer: \"$(grep -m1 '^writer: from' "$A/exec/$WID3/log")\", then up to ack $(acked "$A/exec/$WID3/log")"
rm -f /etc/nextgen/live && LIVEOURS=0
say "PASS 1.10 with the old server stopped: a live machine and an unlabelled volume each refuse fresh until named; then the labels and the highest version of pg are taken, each named, and the writer goes on"

PASSED=1
say ""
say "PASS"
