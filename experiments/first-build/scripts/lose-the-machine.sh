#!/usr/bin/env bash
# shellcheck disable=SC2016 # commands quoted to run on a machine
# lose-the-machine.sh: the demonstration of plans/lose-the-machine.md (slice L8, "Build log: L8").
# A Postgres app's volume is backed up from machine A to a target on machine B; A is lost; the
# volume comes back on B from the newest good backup, with the saved declarations and the
# recovery key alone, while the app's writer stays held until a person lifts it.
#
#   scripts/lose-the-machine.sh fake        # D.0 only: the fake-node steps, no machine
#   scripts/lose-the-machine.sh             # D.0, then D.1 to D.15 on two machines
#   scripts/lose-the-machine.sh machines    # D.1 to D.15 only
#   scripts/lose-the-machine.sh clean       # after a failed run: what it left on A and B removed
#
# LOSE_A_SSH and LOSE_B_SSH name the two machines as ssh hosts, and LOSE_SSH_CONFIG, if set, is
# the ssh configuration file to read for them; each may come from the environment or from
# experiments/local.env. Their values are never printed, nor any address. Each machine is a
# fresh Ubuntu 24.04 (amd64) with passwordless sudo, an empty second disk for its volume group,
# and the network to fetch packages and the Postgres image. Without them, D.1 to D.15 print
# SKIP and the script exits 0 after D.0.
#
# The script refuses a machine that is marked live (/etc/nextgen/live), has an installation
# (/etc/nextgen, /var/lib/nextgen or /usr/local/bin/nextgen), has no empty second disk, or holds
# its work folder (/var/tmp/nextgen-lose). It never creates, starts or stops a machine. It uses
# test names only: the target is backup.lose.test, written into each machine's /etc/hosts, with
# a certificate from an authority the script makes for the run; no DNS record and no real
# credential is touched. "Destroyed" (D.8) is what a script may do to A: the installation purged,
# the volume group and the disk's signatures removed, its work folder gone, and A not contacted
# again. Deleting the machine is the supervisor's. B is left with the restored cluster, the
# target and the volume group on it: give it back fresh (delete it, or make it again).
#
# On the laptop: a work folder under TMPDIR (kept after a failure, removed after a pass), and in
# it kept/, the three things a person keeps (D.5): the recovery key, the declarations, the
# target's credential (its address and authority are in the declarations).
#
# What it relies on from nextgen and the other scripts: scripts/first/bundle.sh (the binary,
# install.sh and runsc), scripts/home-trial/restore-fresh.sh, `backup key check`, `backup fetch`,
# `backup list`, `backup continue`, `apply --recover`, get volume_backup's fields, the agent's
# journal lines "backup run R of home/pg-data: started" and "...: done: backup ID", the writer's
# "ack N" lines in its instance's log, and the server's test hooks NEXTGEN_BACKUP_PERIOD and
# NEXTGEN_STORE_BACKUP_PERIOD (one minute here, as backup_every says). D.14a and D.14b (added,
# "Build log: losefix") turn B's store backup on as A's was and start its unit by hand: before
# backup continue it must send nothing to the store's repository A wrote, and after it, send.
#
# LOSE_TEST_BREAK=nohold names the writer to --run as well, so it is not held: D.11 must fail.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-all}
case $MODE in fake | all | machines | clean) ;; *) echo "usage: scripts/lose-the-machine.sh [fake|machines|clean]" >&2; exit 1 ;; esac
say() { printf '%s\n' "$*"; }
STEP=setup PASSED=0
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/lose.XXXXXX")
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work folder kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
A_GONE=0 A_TOUCHED=0
cleanup() {
	# A: only before D.8; after it, A is never contacted. B keeps the restored cluster (header).
	if [ "$A_TOUCHED" = 1 ] && [ "$A_GONE" = 0 ] && [ "$PASSED" = 0 ]; then
		say "cleanup: A is left as the failure found it (the installation and its work folder); clean it with: sudo $RD/h destroy, or delete the machine" >&2
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

# ---- D.0: the fake-node steps ------------------------------------------------------------
fake_steps() {
	step "D.0 the fake-node steps"
	local bin=$WORK/nextgen s log res="" n=0
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$bin" ./cmd/nextgen) || fail "go vet or go build"
	# The plan's backup-shapes, backup-fake and backup-plan are these today; the store's own
	# backup and the commands with no cluster beside them, and L6's restore on fake nodes.
	for s in release-10-shapes backup-schedule backup-plan backup-restore store-backup backup-offline; do
		log=$WORK/d0.$s.log
		NEXTGEN=$bin bash "$ROOT/scripts/$s.sh" >"$log" 2>&1 || fail "scripts/$s.sh failed: $(grep -m1 FAIL "$log" || tail -3 "$log")"
		if grep -q '^PASS all steps\|PASS all steps' "$log"; then
			res="$res $s (pass)"
		elif grep -q '^SKIP' "$log" && ! grep -q '^PASS' "$log"; then
			res="$res $s (SKIP $(grep -m1 '^SKIP' "$log" | sed 's/^SKIP \([^:]*\):.*/\1/'), no rest-server here)"
		else
			res="$res $s (pass: $(grep -c '^PASS' "$log") lines)"
		fi
		n=$((n + 1))
		say "   scripts/$s.sh: $(grep -E '^(PASS all steps|SKIP|backup-.*passed)' "$log" | tail -1 | cut -c1-160)"
	done
	say "PASS D.0 the fake-node steps: backup-shapes, backup-fake, backup-plan (today's scripts:$res)"
}
[ "$MODE" = machines ] || [ "$MODE" = clean ] || fake_steps
if [ "$MODE" = fake ]; then
	PASSED=1
	say ""
	say "lose-the-machine.sh fake: D.0 passed"
	exit 0
fi

# ---- the two machines --------------------------------------------------------------------
if [ -f "$ROOT/../local.env" ]; then
	for v in LOSE_A_SSH LOSE_B_SSH LOSE_SSH_CONFIG; do
		eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
	done
fi
if [ -z "${LOSE_A_SSH:-}" ] || [ -z "${LOSE_B_SSH:-}" ]; then
	say "SKIP D.1 to D.15: LOSE_A_SSH and LOSE_B_SSH are not set: no machines"
	PASSED=1
	exit 0
fi
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
[ -n "${LOSE_SSH_CONFIG:-}" ] && SSHO=(-F "$LOSE_SSH_CONFIG" "${SSHO[@]}")
RD=/var/tmp/nextgen-lose
T=root/home
VG=nglose
NAME=backup.lose.test
PORT=8000
RUSER=cluster
ADDRESS=https://$NAME:$PORT/$RUSER
STORE_REPO=$ADDRESS/store
PG_REPO=$ADDRESS/root.home.pg-data
PERIOD=60
RS_VER=0.15.0
RS_SHA=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007
KEPT=$WORK/kept
OUT=""

# A machine's commands run as root through sudo; a script goes on stdin.
sshA() { [ "$A_GONE" = 0 ] || fail "A was destroyed and is not contacted again"; A_TOUCHED=1; ssh "${SSHO[@]}" "$LOSE_A_SSH" "$@"; }
sshB() { ssh "${SSHO[@]}" "$LOSE_B_SSH" "$@"; }
onA() { sshA "sudo -n bash -s"; }
onB() { sshB "sudo -n bash -s"; }
hA() { sshA "sudo -n $RD/h $*"; }
hB() { sshB "sudo -n $RD/h $*"; }
putA() { sshA "sudo -n install -D -m ${2:-600} /dev/stdin $1"; } # putA PATH [MODE] <FILE
putB() { sshB "sudo -n install -D -m ${2:-600} /dev/stdin $1"; }
now() { python3 -I -c 'import time; print("%.3f" % time.time())'; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $(say "$OUT" | tail -8)"; }

# The helper on each machine, $RD/h, run as root. Each subcommand prints one answer.
cat >"$WORK/h" <<'H'
#!/bin/bash
# The demonstration's helper on a machine (scripts/lose-the-machine.sh); run as root.
set -u
RD=/var/tmp/nextgen-lose
cmd=$1
shift
field() { nextgen get "$1" "$2" --tenant "$3" --field "$4" 2>/dev/null | sed 's/^"\(.*\)"$/\1/'; }
wlog() { printf '/var/lib/nextgen/agent/exec/%s-%010d/log\n' "$(nextgen view workload "$1" --tenant "$2" --field instance.id 2>/dev/null)" "$(nextgen view workload "$1" --tenant "$2" --field instance.generation 2>/dev/null)"; }
epoch() { python3 -I -c 'import datetime, re, sys
t = re.sub(r"(\.\d{6})\d+", r"\1", sys.argv[1].replace("Z", "+00:00"))
print("%.3f" % datetime.datetime.fromisoformat(t).timestamp())' "$1"; }
case $cmd in
field) field "$@" ;;
vfield) nextgen view workload "$1" --tenant "$2" --field "$3" 2>/dev/null ;;
# diag NAME TENANT CODE: "STATE ID FACTS" of the newest diagnosis with that code, or "none".
diag)
	for id in $(nextgen list diagnosis --tenant "$2" 2>/dev/null | awk -v n="$1" '$1 == n { print $2 }' | sort -r); do
		out=$(nextgen get --id "$id" 2>/dev/null)
		r=$(printf '%s\n' "$out" | python3 -I -c 'import json, re, sys
f = {}
for line in sys.stdin:
    m = re.match(r"^\s+\d+ (\S+)\s+(.*)$", line)
    if m:
        v = m.group(2).strip()
        f[m.group(1)] = json.loads(v) if v.startswith("\"") else v
if f.get("code") == sys.argv[1]:
    print(f.get("state", ""), sys.argv[2], f.get("facts", ""))' "$3" "$id")
		[ -n "$r" ] && { printf '%s\n' "$r"; exit 0; }
	done
	echo none
	;;
# storegood: the time of the store's newest good backup, from backup.last beside the store.
storegood) python3 -I -c 'import json; print(json.load(open("/var/lib/nextgen/server/backup.last")).get("good_time") or "")' 2>/dev/null ;;
# now: this machine's clock.
now) date +%s.%N | cut -c1-14 ;;
epoch) epoch "$1" ;;
wlog) wlog "$@" ;;
# acked NAME TENANT: the last row the writer's log acknowledges.
acked) sed -n 's/^ack //p' "$(wlog "$1" "$2")" 2>/dev/null | tail -1 ;;
# sampler: the writer's last acknowledged row every 100 ms, with this machine's time.
sampler)
	# The newest generation's log each time: the writer is started again after an OOM kill.
	id=$(nextgen view workload pg-writer --tenant root/home --field instance.id)
	while :; do
		L=$(ls -d /var/lib/nextgen/agent/exec/"$id"-* 2>/dev/null | sort | tail -1)/log
		printf '%s %s\n' "$(date +%s%3N)" "$(tail -n 20 "$L" 2>/dev/null | sed -n 's/^ack //p' | tail -1)"
		sleep 0.1
	done >>"$RD/samples"
	;;
# list KEYFILE: the target's backups of pg-data and of the store, read with backup list.
list)
	nextgen backup list --repo root/home/pg-data="$(cat $RD/pg-repo)" --repo store="$(cat $RD/store-repo)" --credential $RD/cred \
		--secret-key "$1" --cacert $RD/ca.pem --cache $RD/rcache 2>&1
	;;
# count KEYFILE: "N NEWEST" for pg-data at the target.
count) "$0" list "$1" | sed -n 's|^volume root/home/pg-data: \([0-9]*\) backups, the newest \([0-9a-f]*\) .*|\1 \2|p; s|^volume root/home/pg-data: no backups.*|0 none|p' | head -1 ;;
# scount KEYFILE: "N NEWEST TAGS" for the store's own repository at the target.
scount)
	l=$("$0" list "$1")
	n=$(printf '%s\n' "$l" | sed -n "s|^the store's own: \([0-9]*\) backups, the newest \([0-9a-f]*\) .*|\1 \2|p" | head -1)
	printf '%s %s\n' "$n" "$(printf '%s\n' "$l" | awk -v id="${n#* }" '$1 == id { sub(/.*tags=/, ""); print; exit }')"
	;;
# journal: the agent's lines of backup runs, with this machine's time.
journal) journalctl -u nextgen-agent -o short-unix --no-pager 2>/dev/null | grep -E 'backup run |restore run ' ;;
# destroy: what a script may do to a machine: every unit of this run stopped, the installation
# purged, each logical volume, the volume group and the disk's signatures removed, the work
# folders gone. It prints "destroyed" when nothing of it is left.
destroy)
	[ -e /etc/nextgen/live ] && { echo "refusing: /etc/nextgen/live marks this machine live"; exit 1; }
	systemctl stop nextgen-lose-sampler nextgen-lose-target >/dev/null 2>&1
	if [ -f $RD/nextgen/lib/install.sh ] && { [ -e /etc/nextgen ] || [ -e /var/lib/nextgen ]; }; then
		(cd / && bash $RD/nextgen/lib/install.sh remove --purge >/dev/null 2>&1) || echo "remove --purge failed"
	fi
	pv=$(pvs --noheadings -o pv_name -S vg_name=nglose 2>/dev/null | tr -d ' ' | head -1)
	for lv in $(lvs --noheadings -o lv_name nglose 2>/dev/null); do lvremove -qq -y "nglose/$lv" >/dev/null 2>&1; done
	vgremove -qq -y nglose >/dev/null 2>&1
	[ -n "$pv" ] && { pvremove -qq -y "$pv" >/dev/null 2>&1; wipefs -a -q "$pv"; }
	sed -i '/ backup.lose.test$/d' /etc/hosts
	rm -rf $RD /var/lib/nextgen-restore /etc/systemd/system/nextgen-backup.timer.d /etc/systemd/system/nextgen-lose-target.service /usr/local/bin/runsc /usr/local/bin/gvisor-bin
	systemctl daemon-reload
	{ [ -z "$pv" ] || [ -z "$(blkid -p "$pv" 2>/dev/null)" ]; } && ! vgs nglose >/dev/null 2>&1 && [ ! -e /var/lib/nextgen ] && [ ! -e /etc/nextgen ] && [ ! -e $RD ] && echo destroyed
	;;
# lvs: the logical volumes in the volume group.
lvs) lvs --noheadings -o lv_name nglose 2>/dev/null | tr -d ' ' | tr '\n' ' ' ;;
*) echo "h: unknown $cmd" >&2; exit 1 ;;
esac
H

# ---- the machines are fresh --------------------------------------------------------------
if [ "$MODE" = clean ]; then
	# Only a machine this script prepared, which holds its helper; the machine itself stays.
	# The helper is this run's, so that a fix to destroy reaches a machine an older run left.
	for m in A B; do
		if "ssh$m" "test -x $RD/h"; then
			"put$m" $RD/h 755 <"$WORK/h"
			r=$("ssh$m" "sudo -n $RD/h destroy" 2>&1)
			say "clean: $m: ${r:-no answer}"
		else
			say "clean: $m holds nothing of this script ($RD/h is not there); nothing was changed"
		fi
	done
	PASSED=1
	exit 0
fi
step "setup: the two machines are fresh; the bundle, the target's authority, the credential"
check_fresh() { # check_fresh A|B: refuses a machine marked live, installed, or without an empty disk
	local r
	r=$("ssh$1" 'sudo -n bash -s' <<'EOF'
[ -e /etc/nextgen/live ] && { echo "marked live (/etc/nextgen/live)"; exit 0; }
for p in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen /var/tmp/nextgen-lose; do [ -e $p ] && { echo "has an installation or a run's folder ($p)"; exit 0; }; done
[ "$(uname -m)" = x86_64 ] || { echo "not amd64"; exit 0; }
d=""
for n in $(lsblk -dn -o NAME,TYPE | awk '$2 == "disk" { print $1 }'); do
	[ "$(lsblk -n -o NAME /dev/$n | wc -l)" = 1 ] || continue
	[ -z "$(blkid -p /dev/$n 2>/dev/null)" ] || continue
	findmnt -rn -S /dev/$n >/dev/null && continue
	d=/dev/$n; break
done
[ -n "$d" ] || { echo "no empty second disk"; exit 0; }
echo "fresh $d"
EOF
)
	case $r in "fresh /dev/"*) say "${r#fresh }" ;; *) say "REFUSED: ${r:-does not answer over ssh}" ;; esac
}
DISK_A=$(check_fresh A) DISK_B=$(check_fresh B)
case $DISK_A in /dev/*) ;; *) fail "machine A: $DISK_A; nothing was changed" ;; esac
case $DISK_B in /dev/*) ;; *) fail "machine B: $DISK_B; nothing was changed" ;; esac
say "   A and B: fresh Ubuntu, amd64, no installation, an empty disk each for the volume group"

# The bundle: the binary, install.sh with its units, runsc.
OUTB=$("$ROOT/scripts/first/bundle.sh" --arch amd64 --out "$WORK/bundle" 2>"$WORK/bundle.err") || fail "bundle.sh: $(tail -3 "$WORK/bundle.err")"
BUNDLE=$(say "$OUTB" | tail -1)
[ -f "$BUNDLE" ] || fail "bundle.sh printed no bundle"
# The laptop's own binary, for key check (D.5).
(cd "$ROOT" && nice -n 19 go build -p 2 -o "$WORK/nextgen-here" ./cmd/nextgen) || fail "go build for the laptop"
# The target's authority and certificate, for the test name only.
mkdir -p "$WORK/ca" "$KEPT/declarations"
(
	cd "$WORK/ca" || exit 1
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=lose-the-machine test target authority" -keyout ca.key -out ca.pem 2>/dev/null &&
		openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$NAME" -keyout leaf.key -out leaf.csr 2>/dev/null &&
		printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$NAME" >leaf.ext &&
		openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile leaf.ext -out leaf.pem 2>/dev/null
) || fail "making the target's test authority"
# The cluster's credential at the target: it may write and read, not delete (append-only).
umask 077
RPASS=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
printf '%s:%s\n' "$RUSER" "$RPASS" >"$KEPT/credential"
printf '%s:{SHA}%s\n' "$RUSER" "$(printf %s "$RPASS" | openssl dgst -binary -sha1 | base64)" >"$WORK/htpasswd"
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$WORK/wrong.key"
printf '\n' >>"$WORK/wrong.key"
umask 022
MARK=lose-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')
# The saved declarations: root.json (the tenant and the target), root.home.json (the app).
python3 -I - "$ROOT/examples/postgres" "$KEPT/declarations" "$ADDRESS" "$WORK/ca/ca.pem" "$MARK" <<'PY' || fail "writing the declarations"
import json, sys
ex, out, address, ca, mark = sys.argv[1:6]
def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}
json.dump({"changes": [
    put("tenant", "home", {"description": "the app of scripts/lose-the-machine.sh, " + mark}),
    put("backup_target", "default", {"protocol": "restic-rest", "address": address, "credential": "backup-target", "ca": open(ca).read()}),
]}, open(out + "/root.json", "w"), indent=1)
pg = [c for c in json.load(open(ex + "/postgres.json"))["changes"] if c["name"] == "pg"][0]
w = json.load(open(ex + "/writer.json"))["changes"][0]
json.dump({"changes": [
    put("volume", "pg-data", {"class": "pinned", "size": "256Mi", "backup_every": "1m"}),
    pg, w,
]}, open(out + "/root.home.json", "w"), indent=1)
PY
printf 'NEXTGEN_TEST_HOOKS=1\nNEXTGEN_BACKUP_PERIOD=%ss\nNEXTGEN_STORE_BACKUP_PERIOD=%ss\n' $PERIOD $PERIOD >"$WORK/server.env"
say "   the bundle $(basename "$BUNDLE"); a test authority for $NAME; a credential and a wrong key made here, never printed"

# Both machines: the bundle unpacked, the packages, runsc, the volume group, the target's name.
BIP=$(sshB "ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p'")
[ -n "$BIP" ] || fail "machine B has no IPv4 address on its default route"
prep() { # prep A|B DISK
	"put$1" $RD/bundle.tgz 644 <"$BUNDLE" &&
		"put$1" $RD/h 755 <"$WORK/h" &&
		"put$1" $RD/nextgen/lib/restore-fresh.sh 755 <"$ROOT/scripts/home-trial/restore-fresh.sh" &&
		"put$1" $RD/ca.pem 644 <"$WORK/ca/ca.pem" &&
		"put$1" $RD/cred 600 <"$KEPT/credential" &&
		"put$1" $RD/server.env 600 <"$WORK/server.env" || return 1
	"on$1" <<EOF
set -e
cd $RD
tar -xzf bundle.tgz
printf '%s\n' "$PG_REPO" >pg-repo
printf '%s\n' "$STORE_REPO" >store-repo
DEBIAN_FRONTEND=noninteractive apt-get update -q >apt.out 2>&1
DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends skopeo umoci nftables lvm2 restic >>apt.out 2>&1
cp -a nextgen/runsc/gvisor-bin /usr/local/bin/gvisor-bin
install -m 755 nextgen/runsc/runsc /usr/local/bin/runsc
pvcreate -qq $2 && vgcreate -qq $VG $2
grep -q ' $NAME\$' /etc/hosts || printf '%s %s\n' "$BIP" "$NAME" >>/etc/hosts
EOF
}
prep A "$DISK_A" >"$WORK/prep.A" 2>&1 &
pa=$!
prep B "$DISK_B" >"$WORK/prep.B" 2>&1 || fail "preparing B: $(tail -3 "$WORK/prep.B")"
wait $pa || fail "preparing A: $(tail -3 "$WORK/prep.A")"
say "   both: skopeo, umoci, nftables, lvm2 and restic from the distribution; runsc from the bundle; the volume group $VG on the empty disk; $NAME in /etc/hosts"

# ======================================================================================
step "D.1 the target runs on B and refuses a delete from the cluster's credential"
putB $RD/target/htpasswd 600 <"$WORK/htpasswd" && putB $RD/target/leaf.pem 644 <"$WORK/ca/leaf.pem" && putB $RD/target/leaf.key 600 <"$WORK/ca/leaf.key" || fail "copying the target's files"
OUT=$(onB 2>&1 <<EOF
set -e
cd $RD
curl -fsSL -o rs.tgz https://github.com/restic/rest-server/releases/download/v$RS_VER/rest-server_${RS_VER}_linux_amd64.tar.gz
[ "\$(sha256sum rs.tgz | cut -d' ' -f1)" = $RS_SHA ] || { echo "rest-server's tarball does not have the pinned SHA-256"; exit 1; }
tar -xzf rs.tgz && install -m 755 rest-server_${RS_VER}_linux_amd64/rest-server $RD/rest-server
mkdir -p $RD/target/data
# A unit file, not a transient unit: D.6 stops it and D.7 starts it again.
printf '[Unit]\nDescription=the backup target of scripts/lose-the-machine.sh\n[Service]\nExecStart=%s\n' \
	"$RD/rest-server --listen :$PORT --path $RD/target/data --append-only --private-repos --htpasswd-file $RD/target/htpasswd --tls --tls-cert $RD/target/leaf.pem --tls-key $RD/target/leaf.key" \
	>/etc/systemd/system/nextgen-lose-target.service
systemctl daemon-reload
systemctl start nextgen-lose-target
for i in \$(seq 50); do curl -s -o /dev/null --cacert ca.pem https://$NAME:$PORT/ && break; sleep 0.2; done
# A repository made with the cluster's credential, then a delete of its config.
export RESTIC_REPOSITORY=rest:https://$RUSER:\$(cut -d: -f2- cred)@$NAME:$PORT/$RUSER/d1-probe RESTIC_PASSWORD=probe RESTIC_CACERT=$RD/ca.pem RESTIC_CACHE_DIR=$RD/rcache
restic init -q >/dev/null
code=\$(printf 'user = "%s"\n' "\$(cat cred)" | curl -s -o /dev/null -w '%{http_code}' -K - --cacert ca.pem -X DELETE https://$NAME:$PORT/$RUSER/d1-probe/config)
restic cat config >/dev/null && echo "delete \$code; config still read"
EOF
)
case $OUT in *"delete 403; config still read"*) ;; *) fail "the target did not refuse the delete: $(say "$OUT" | tail -3)" ;; esac
say "PASS D.1 the target runs on B and refuses a delete from the cluster's credential (rest-server $RS_VER, its release's SHA-256, append-only with private repositories, over TLS from the run's authority as $NAME; a DELETE of a repository's config with the cluster's credential: HTTP 403, and the repository still opens)"

# ======================================================================================
step "D.2 A is installed fresh; pg and its writer run; the plan warned of nothing"
putA $RD/declarations/root.json 600 <"$KEPT/declarations/root.json" && putA $RD/declarations/root.home.json 600 <"$KEPT/declarations/root.home.json" || fail "copying the declarations"
OUT=$(onA 2>&1 <<EOF
set -e
cd $RD
bash nextgen/lib/install.sh install --bin $RD/nextgen/bin/nextgen --node node-a --volume-group $VG --backup >install.out 2>&1 || { tail -5 install.out; exit 1; }
cat server.env >>/etc/nextgen/server.env
install -m 600 cred /etc/nextgen/backup.cred
install -m 644 ca.pem /etc/nextgen/backup-ca.pem
printf 'NEXTGEN_BACKUP_TARGET=\nNEXTGEN_BACKUP_REPO=%s\nNEXTGEN_BACKUP_CREDENTIAL=/etc/nextgen/backup.cred\nNEXTGEN_BACKUP_CA=/etc/nextgen/backup-ca.pem\n' "$STORE_REPO" >/etc/nextgen/backup.env
chmod 600 /etc/nextgen/backup.env
# The store's own timer, every minute here (the period of this demonstration).
mkdir -p /etc/systemd/system/nextgen-backup.timer.d
printf '[Timer]\nOnCalendar=\nOnCalendar=*:*:00\nRandomizedDelaySec=0\nAccuracySec=1s\n' >/etc/systemd/system/nextgen-backup.timer.d/lose.conf
systemctl daemon-reload
systemctl restart nextgen-server && systemctl restart nextgen-agent && systemctl restart nextgen-backup.timer
for i in \$(seq 120); do nextgen status >/dev/null 2>&1 && break; sleep 0.5; done
cut -d: -f1 cred | tr -d '\n' >cred.user && cut -d: -f2- cred | tr -d '\n' >cred.pass
nextgen secret set backup-target username=@$RD/cred.user password=@$RD/cred.pass --tenant root >/dev/null
rm -f cred.user cred.pass
nextgen apply -f declarations/root.json --tenant root --no-wait >root.out 2>&1 || { cat root.out; exit 1; }
nextgen secret generate pg password --tenant $T >/dev/null
nextgen plan -f declarations/root.home.json --tenant $T 2>&1
nextgen apply -f declarations/root.home.json --tenant $T --no-wait >apply.out 2>&1 || { cat apply.out; exit 1; }
EOF
)
[ $? = 0 ] || fail "installing A: $(say "$OUT" | tail -5)"
APLAN=$OUT
need "pg-data" "the plan of the app"
case $APLAN in *"warning["*) fail "the plan of the app warned: $(say "$APLAN" | grep -m3 'warning\[')" ;; esac
need "backed up" "the plan of the app"
end=$((SECONDS + 600))
until [ "$(hA vfield pg $T ready)" = ready ] && [ "$(hA vfield pg-writer $T ready)" = ready ]; do
	[ "$SECONDS" -ge "$end" ] && fail "pg and its writer are not ready in 600 s: $(sshA "sudo -n nextgen view workload pg --tenant $T" 2>&1 | tail -6)"
	sleep 3
done
until [ "$(hA acked pg-writer $T)" -ge 20 ] 2>/dev/null; do [ "$SECONDS" -ge "$end" ] && fail "the writer acknowledged $(hA acked pg-writer $T) rows"; sleep 1; done
sshA "sudo -n systemd-run --quiet --unit nextgen-lose-sampler $RD/h sampler" || fail "starting the sampler on A"
say "   the plan of the app: $(say "$APLAN" | grep -m1 'backed up' | sed 's/^ *//' | cut -c1-200)"
say "PASS D.2 A is installed fresh; pg and its writer run; the plan of the app warned of nothing, because a target is declared (install.sh install --backup from the bundle; the writer at row $(hA acked pg-writer $T))"

# ======================================================================================
step "D.3 on a period of one minute, three backups of home/pg-data and one of the store"
end=$((SECONDS + 6 * PERIOD + 60))
while :; do
	C=$(hA count /etc/nextgen/secrets.key)
	N=${C%% *}
	OUT=$(hA list /etc/nextgen/secrets.key)
	[ "${N:-0}" -ge 3 ] 2>/dev/null && has "the store's own: " && ! has "the store's own: no backups" && break
	[ "$SECONDS" -ge "$end" ] && fail "after $((6 * PERIOD + 60)) s the target holds: $(say "$OUT" | grep -E "^(volume|the store's own)" | tr '\n' ';')"
	sleep 10
done
NEWEST=$(hA field volume_backup pg-data $T newest)
case $NEWEST in "${C#* }"*) ;; *)
	sleep 5
	C=$(hA count /etc/nextgen/secrets.key)
	NEWEST=$(hA field volume_backup pg-data $T newest)
	case $NEWEST in "${C#* }"*) ;; *) fail "get volume_backup names $NEWEST; the target's newest is ${C#* }" ;; esac
	;;
esac
say "   $(say "$OUT" | grep -E "^(volume|the store's own)" | sed 's/^/   /' | tr '\n' ' ')"
say "PASS D.3 on a period of one minute, three backups of home/pg-data and one of the store are at the target; get backup names the newest (${C%% *} of pg-data; get volume_backup pg-data's newest is ${NEWEST:0:12}..., the target's newest)"

# ======================================================================================
step "D.4 the target's files hold nothing plain; a wrong key opens nothing"
putA $RD/wrong.key 600 <"$WORK/wrong.key" || fail "copying the wrong key"
# Markers, each first shown plain where it was made: a line of pg_hba.conf in the volume, the
# tenant's description in the store's files, and the value of the pg password.
VID=$(hA field volume pg-data $T id)
OUT=$(onA 2>&1 <<EOF
f=/var/lib/nextgen/agent/volumes/$VID/data/pg_hba.conf
grep -q 'PostgreSQL Client Authentication Configuration File' \$f && echo "volume marker plain"
grep -rqF "$MARK" /var/lib/nextgen/server/ && echo "store marker plain"
p=/run/nextgen/secrets/\$($RD/h wlog pg-writer $T | sed "s|.*/exec/||; s|/log\$||")/files/0
[ -f "\$p" ] && head -c 200 "\$p" >$RD/pgpass.probe && echo "secret probe taken"
EOF
)
need "volume marker plain"
need "store marker plain"
need "secret probe taken"
sshA "sudo -n cat $RD/pgpass.probe" >"$WORK/pgpass.probe" && sshA "sudo -n rm -f $RD/pgpass.probe" || fail "reading the secret's probe"
putB $RD/probe.pgpass 600 <"$WORK/pgpass.probe" && rm -f "$WORK/pgpass.probe"
OUT=$(onB 2>&1 <<EOF
n=\$(find $RD/target/data -type f | wc -l)
hit=""
grep -rqF 'PostgreSQL Client Authentication Configuration File' $RD/target/data && hit="\$hit volume"
grep -rqF "$MARK" $RD/target/data && hit="\$hit store"
grep -rqF -f $RD/probe.pgpass $RD/target/data && hit="\$hit secret"
rm -f $RD/probe.pgpass
echo "files \$n hits[\$hit]"
EOF
)
case $OUT in *"hits[]"*) ;; *) fail "the target's files hold a marker: $OUT" ;; esac
NF=$(say "$OUT" | sed -n 's/.*files \([0-9]*\) .*/\1/p')
OUT=$(sshA "sudo -n nextgen backup list --repo root/home/pg-data=$PG_REPO --repo store=$STORE_REPO --credential $RD/cred --secret-key $RD/wrong.key --cacert $RD/ca.pem --cache $RD/rcache-wrong" 2>&1)
[ $? != 0 ] || fail "backup list under a wrong key exited 0: $OUT"
need "wrong key" "backup list under a wrong key"
case $OUT in *"backups, the newest"*) fail "a wrong key listed a backup: $OUT" ;; esac
sshA "sudo -n rm -rf $RD/rcache-wrong"
say "   under a wrong key: $(say "$OUT" | grep -m1 'wrong key' | cut -c1-160)"
say "PASS D.4 the target's files hold no row of the writer's and no secret's value; restic with a wrong key opens nothing ($NF files at the target hold neither a line of pg_hba.conf, plain in the volume, nor the tenant's marker, plain in the store's files, nor the pg password's value; the writer's rows are integers and times in Postgres's own format, so the volume's text stands for them; backup list under a wrong key reads no backup)"

# ======================================================================================
step "D.5 the laptop holds the three things and nothing else"
sshA "sudo -n cat /etc/nextgen/secrets.key" >"$KEPT/recovery.key" && chmod 600 "$KEPT/recovery.key" || fail "copying the recovery key"
HERE_ID=$("$WORK/nextgen-here" backup key check --secret-key "$KEPT/recovery.key" 2>&1 | sed -n 's/^key \([0-9a-f]*\).*/\1/p' | head -1)
OUT=$(sshA "sudo -n nextgen backup key check --secret-key /etc/nextgen/secrets.key --dir /var/lib/nextgen/server" 2>&1)
RUN_ID=$(say "$OUT" | sed -n 's/^key \([0-9a-f]*\).*/\1/p' | head -1)
[ -n "$HERE_ID" ] && [ "$HERE_ID" = "$RUN_ID" ] || fail "the laptop's key is $HERE_ID; the running store's is $RUN_ID: $OUT"
LIST=$(cd "$KEPT" && find . -type f | sort | tr '\n' ' ')
[ "$LIST" = "./credential ./declarations/root.home.json ./declarations/root.json ./recovery.key " ] || fail "the laptop's folder holds $LIST"
say "   key check, here: key $HERE_ID; on A, against the running store's sealed file: $(say "$OUT" | grep -v '^key ' | head -1 | cut -c1-160)"
say "PASS D.5 the laptop holds the three things and nothing else: the key (its identifier equals the running one), the declarations, the target's address and credential ($LIST; the address and the target's authority are in root.json's backup_target; key $HERE_ID)"

# ======================================================================================
step "D.6 the target stops answering: [stale] and [store-stale] open"
sshB "sudo -n systemctl stop nextgen-lose-target" || fail "stopping the target"
TSTOP=$(hA now)
LAST_AT=$(hA field volume_backup pg-data $T newest_at)
LAST_E=$(hA epoch "$LAST_AT")
SLAST=$(hA storegood)
[ -n "$SLAST" ] || fail "the store's backup.last names no good backup"
SLAST_E=$(hA epoch "$SLAST")
OS="" OT="" end=$((SECONDS + 3 * PERIOD + 90))
while [ -z "$OS" ] || [ -z "$OT" ]; do
	if [ -z "$OS" ]; then r=$(hA diag pg-data $T R0307); case $r in "open "*) OS=$(hA now) FS=$r ;; esac; fi
	if [ -z "$OT" ]; then r=$(hA diag default root R0901); case $r in "open "*) OT=$(hA now) FT=$r ;; esac; fi
	[ "$SECONDS" -ge "$end" ] && fail "after the target stopped: R0307 ${OS:-not open}, R0901 ${OT:-not open}, in $((3 * PERIOD + 90)) s"
	sleep 2
done
S_V=$(secs "$LAST_E" "$OS") S_T=$(secs "$SLAST_E" "$OT")
awk -v a="$S_V" -v b="$S_T" -v p=$PERIOD 'BEGIN { exit !(a <= 2 * p + 15 && b <= 2 * p + 15) }' || fail "R0307 opened $S_V s and R0901 $S_T s after the last good backup: over two periods ($((2 * PERIOD)) s) and 15 s"
say "   R0307 on pg-data: $(say "$FS" | cut -d' ' -f3- | cut -c1-220)"
say "   R0901 on the target: $(say "$FT" | cut -d' ' -f3- | cut -c1-220)"
say "PASS D.6 the target stops answering: [stale] opens on home/pg-data and [store-stale] on the target within two periods of the last good backup; S seconds, measured (R0307 S = $S_V s after pg-data's last good backup, R0901 S = $S_T s after the store's, the period $PERIOD s; the target stopped $(secs "$LAST_E" "$TSTOP") s after pg-data's last good backup)"

# ======================================================================================
step "D.7 the target answers again: the next run is good and both close"
sshB "sudo -n systemctl start nextgen-lose-target" || fail "starting the target again"
OLD=$(hA field volume_backup pg-data $T newest)
end=$((SECONDS + 4 * PERIOD + 60))
CV="" CT=""
while [ -z "$CV" ] || [ -z "$CT" ]; do
	if [ -z "$CV" ]; then n=$(hA field volume_backup pg-data $T newest); r=$(hA diag pg-data $T R0307); [ -n "$n" ] && [ "$n" != "$OLD" ] && case $r in "open "*) ;; *) CV=$n ;; esac; fi
	if [ -z "$CT" ]; then r=$(hA diag default root R0901); case $r in "open "*) ;; *) CT=${r%% *} ;; esac; fi
	[ "$SECONDS" -ge "$end" ] && fail "after the target came back: a good backup ${CV:-not made}, R0901 ${CT:-still open}"
	sleep 2
done
B7=$CV
# N1 and N2: the writer's last row acknowledged before the run began, and the first after it
# ended, from the agent's journal (its times) and A's samples (the same clock).
n12() { # n12 BACKUP: sets RUN7, TB, TE, N1 and N2 for the run that made BACKUP
	RUN7=$(grep -F "done: backup ${1:0:8}," "$WORK/journal.A" | sed -n 's/.*backup run \([^ ]*\) of .*/\1/p' | head -1)
	[ -n "$RUN7" ] || fail "the agent's journal has no run that made backup $1"
	TB=$(grep -F "backup run $RUN7 of home/pg-data: started" "$WORK/journal.A" | awk '{ print $1 }' | head -1)
	TE=$(grep -F "backup run $RUN7 of home/pg-data: done" "$WORK/journal.A" | awk '{ print $1 }' | head -1)
	[ -n "$TB" ] && [ -n "$TE" ] || fail "no start or end of run $RUN7 in the agent's journal"
	read -r N1 KE <<EOR
$(awk -v b="$TB" -v e="$TE" '{ t = $1 / 1000; if ($2 != "") { if (t <= b) n1 = $2; if (t <= e) ke = $2 } } END { print n1, ke }' "$WORK/samples.A")
EOR
	[ -n "$N1" ] && [ -n "$KE" ] || fail "the samples do not cover run $RUN7"
	N2=$((KE + 1))
}
hA journal >"$WORK/journal.A" || true
sshA "sudo -n cat $RD/samples" >"$WORK/samples.A"
n12 "$B7"
say "   backup ${B7:0:12}... by run $RUN7, $(secs "$TB" "$TE") s on the node; R0307 and R0901 ended"
say "PASS D.7 the target answers again: the next run is good and both close; the writer's last acknowledged row before this backup began is N1, the first after it ended is N2 (N1 = $N1, N2 = $N2)"

# ======================================================================================
step "D.8 the writer goes on to row N3; then A is destroyed"
until [ "$(hA acked pg-writer $T)" -ge $((N2 + 20)) ] 2>/dev/null; do sleep 0.5; done
OUT=$(onA 2>&1 <<EOF
cd $RD
bash nextgen/lib/install.sh remove >remove.out 2>&1 || { tail -3 remove.out; exit 1; }
sleep 1
systemctl stop nextgen-lose-sampler 2>/dev/null
echo removed
EOF
)
need removed "removing A's installation"
hA journal >"$WORK/journal.A" 2>/dev/null || true
sshA "sudo -n cat $RD/samples" >"$WORK/samples.A"
read -r N3 TLOSS <<EOF
$(awk '$2 != "" { if ($2 != last) { last = $2; t = $1 } } END { printf "%s %.3f\n", last, t / 1000 }' "$WORK/samples.A")
EOF
[ -n "$N3" ] && [ "$N3" -gt "$N2" ] || fail "the writer's last row $N3 is not past N2 $N2"
LATER=$(grep -E 'backup run [^ ]* of home/pg-data: done: backup' "$WORK/journal.A" | awk -v b="$TE" '$1 > b' | wc -l | tr -d ' ')
OUT=$(hA destroy 2>&1)
need destroyed "destroying A"
OUT=$(sshA "[ -z \"\$(sudo -n blkid -p $DISK_A 2>/dev/null)\" ] && echo blank" 2>&1)
need blank "the disk's signatures on A"
A_GONE=1
say "   A: the units removed and every instance stopped, then remove --purge (the store, /etc/nextgen with the root key), every logical volume, the volume group and the disk's signatures, the work folder; A is not contacted again"
say "PASS D.8 the writer goes on to row N3; then A is destroyed: the installation purged, the volume group and its signatures removed, and A is not contacted again (N3 = $N3; $LATER backups of pg-data were made after ${B7:0:12}... before the agent stopped)"

# ======================================================================================
step "D.9 on B, with a wrong key: nothing comes back and nothing starts"
putB $RD/wrong.key 600 <"$WORK/wrong.key" && putB $RD/declarations/root.json 600 <"$KEPT/declarations/root.json" && putB $RD/declarations/root.home.json 600 <"$KEPT/declarations/root.home.json" || fail "copying to B"
WID=$("$WORK/nextgen-here" backup key check --secret-key "$WORK/wrong.key" 2>&1 | sed -n 's/^key \([0-9a-f]*\).*/\1/p' | head -1)
OUT=$(sshB "cd $RD && sudo -n $RD/nextgen/bin/nextgen backup fetch --target $STORE_REPO --credential $RD/cred --secret-key $RD/wrong.key --cacert $RD/ca.pem --to $RD/fetch-wrong 2>&1; echo exit \$?; echo left \$(ls -d $RD/fetch-wrong* 2>/dev/null | wc -l)" 2>&1)
case $OUT in *"exit 0"*) fail "fetch under a wrong key exited 0: $OUT" ;; esac
need "left 0" "fetch under a wrong key: something was left;"
case $OUT in *"$WID"*) ;; *) fail "fetch under a wrong key does not name its identifier $WID: $OUT" ;; esac
FETCHW=$(say "$OUT" | grep -v '^exit \|^left ' | head -1 | cut -c1-220)
# restore-fresh.sh with the wrong key stops at its first step, with nothing changed.
OUT=$(sshB "cd $RD && sudo -n $RD/nextgen/lib/restore-fresh.sh --key $RD/wrong.key --declarations $RD/declarations --credential $RD/cred --run pg --bin $RD/nextgen/bin/nextgen --node node-b --volume-group $VG" 2>&1)
[ $? != 0 ] || fail "restore-fresh.sh under a wrong key went on: $(say "$OUT" | tail -3)"
need "A wrong key stops here" "restore-fresh.sh under a wrong key"
sshB "[ ! -e /etc/nextgen ] && [ ! -e /var/lib/nextgen ] && [ ! -e /var/lib/nextgen-restore ]" || fail "restore-fresh.sh under a wrong key changed the machine"
# An install that runs under a key that is not the one: the server's own new key (a key file
# with no sealed file beside it is refused at the server's start, so this is the install a
# wrong key can make). Its node is ordered to make pg-data from the backup, and makes nothing.
OUT=$(onB 2>&1 <<EOF
set -e
cd $RD
bash nextgen/lib/install.sh install --bin $RD/nextgen/bin/nextgen --node node-b --volume-group $VG --backup >install-wrong.out 2>&1 || { tail -5 install-wrong.out; exit 1; }
cat server.env >>/etc/nextgen/server.env
systemctl restart nextgen-server && systemctl restart nextgen-agent
for i in \$(seq 120); do nextgen status >/dev/null 2>&1 && break; sleep 0.5; done
cut -d: -f1 cred | tr -d '\n' >cred.user && cut -d: -f2- cred | tr -d '\n' >cred.pass
nextgen secret set backup-target username=@$RD/cred.user password=@$RD/cred.pass --tenant root >/dev/null
rm -f cred.user cred.pass
nextgen apply -f declarations/root.json --tenant root --no-wait >/dev/null
nextgen secret generate pg password --tenant $T >/dev/null
nextgen apply --recover --run pg -f declarations/root.home.json --tenant $T --no-wait >recover-wrong.out 2>&1
nextgen backup key check --secret-key /etc/nextgen/secrets.key | sed -n 's/^key //p'
EOF
)
[ $? = 0 ] || fail "the install under another key: $(say "$OUT" | tail -4)"
BID=$(say "$OUT" | tail -1 | cut -d' ' -f1)
end=$((SECONDS + 300)) R112=""
until OUT=$(sshB "sudo -n nextgen view workload pg --tenant $T" 2>&1) && has R0112 && has "do not open under this cluster's key"; do
	[ "$SECONDS" -ge "$end" ] && fail "no R0112 on pg saying the key is not the one in 300 s: $(sshB "sudo -n nextgen view workload pg --tenant $T" 2>&1 | tail -5)"
	sleep 3
done
R112=$(say "$OUT" | grep -m1 "do not open under this cluster's key")
[ -z "$(hB lvs)" ] || fail "a logical volume was made under another key: $(hB lvs)"
[ "$(hB vfield pg $T ready)" != ready ] || fail "pg is ready under another key"
# By process name: a match on the command line would find this check's own shell.
sshB "ps -eo comm= | grep -q '^runsc'" && fail "a sandbox runs under another key: $(sshB "ps -eo pid=,comm= | grep ' runsc'")"
OUT=$(onB 2>&1 <<EOF
cd $RD
bash nextgen/lib/install.sh remove --purge >/dev/null 2>&1 || echo "remove failed"
[ ! -e /etc/nextgen ] && [ ! -e /var/lib/nextgen ] && [ -z "\$(lvs --noheadings $VG 2>/dev/null)" ] && echo clean
EOF
)
need clean "removing the install under another key"
say "   fetch: $FETCHW"
say "   restore-fresh.sh: stopped at step 1; the install under the server's own key ($BID): $(say "$R112" | sed 's/^ *//' | cut -c1-200)"
say "PASS D.9 on B, with a wrong key: fetch brings nothing and says the key is not the one; an install under that key makes no volume and starts nothing, and R0112 says why (the wrong key $WID: fetch wrote nothing, restore-fresh.sh stopped at its first step with the machine unchanged; an install that runs under a key not the one, the server's own new key $BID: no logical volume, pg not started; then removed with --purge)"

# ======================================================================================
step "D.10 on B, with the right key: install, fetch, secrets adopted, apply --recover"
putB $RD/recovery.key 600 <"$KEPT/recovery.key" || fail "copying the recovery key"
RUNS="--run pg"
[ "${LOSE_TEST_BREAK:-}" = nohold ] && { RUNS="--run pg --run pg-writer"; say "   LOSE_TEST_BREAK=nohold: the writer is named to --run too, and is not held"; }
T10=$(now) B10=$(hB now)
B10=${B10%%.*}
OUT=$(sshB "cd $RD && sudo -n $RD/nextgen/lib/restore-fresh.sh --key $RD/recovery.key --declarations $RD/declarations --credential $RD/cred $RUNS --bin $RD/nextgen/bin/nextgen --node node-b --volume-group $VG --server-env $RD/server.env" 2>&1)
RC=$?
T11=$(now)
say "$OUT" >"$WORK/restore-fresh.out"
[ "$RC" = 0 ] || fail "restore-fresh.sh: $(say "$OUT" | tail -6)"
need "stopped before the lift" "restore-fresh.sh"
case $OUT in *"$RPASS"*) fail "restore-fresh.sh printed the credential" ;; esac
grep -E '^\$ |step [0-9] took|adopted|recover:' "$WORK/restore-fresh.out" | cut -c1-200 | sed 's/^/   /'
ADOPT=$(grep -c 'adopted' "$WORK/restore-fresh.out")
say "PASS D.10 on B, with the right key: install, fetch, secrets adopted (no value typed or printed), apply --recover with pg named to run (restore-fresh.sh, $ADOPT adoption lines, the credential's value in none of its output)"

# ======================================================================================
step "D.11 pg-data is made from the newest backup; pg starts and replays; the writer is held"
MF=$(hB field volume_backup pg-data $T made_from)
MFAT=$(hB field volume_backup pg-data $T made_from_at)
MFBY=$(hB field volume_backup pg-data $T made_from_store)
C=$(hB count $RD/recovery.key)
case "$MF" in "${C#* }"*) ;; *) fail "pg-data was made from $MF; the target's newest is ${C#* }" ;; esac
PLOG=$(hB wlog pg $T)
OUT=$(sshB "sudo -n grep -m3 -E 'not properly shut down|automatic recovery in progress|redo starts at|redo done at|database system is ready' $PLOG" 2>&1)
has "redo starts at" || has "automatic recovery" || fail "pg's log does not show a replay: $OUT"
WH=$(hB field workload pg-writer $T hold)
WI=$(hB vfield pg-writer $T instance.node)
WSTATE=$(sshB "sudo -n nextgen view workload pg-writer --tenant $T" 2>&1 | grep -m1 -i 'held\|hold' | sed 's/^ *//')
if [ "$WH" != recovering ] || [ -n "$WI" ]; then
	fail "the writer is not held: hold \"$WH\", placed on \"$WI\": $WSTATE"
fi
say "   pg-data made from ${MF:0:12}..., taken $MFAT by store $MFBY; pg: $(say "$OUT" | sed 's/^.*LOG: *//' | tr '\n' ';' | cut -c1-200)"
say "PASS D.11 pg-data is made from the newest backup; pg starts and replays; the writer is held and has written nothing (made from ${MF:0:12}..., the newest the target lists; the writer held (recovering), never placed)"

# ======================================================================================
step "D.12 the rows are 1 to K with no gap; N1 <= K < N2; the gap from K+1 to N3"
# A job in the tenant reads the table through pg, with the adopted password, and exits.
python3 -I - "$KEPT/declarations/root.home.json" "$WORK/check.json" <<'PY' || fail "writing the check job"
import json, sys
w = json.load(open(sys.argv[1]))["changes"][2]["fields"]
f = {"image": w["image"], "user": w["user"], "lifecycle": "job", "memory": "64Mi", "calls": ["pg"], "secrets": w["secrets"],
     "command": ["sh", "-c", "export PGPASSWORD=\"$(cat /run/secrets/pg-password)\" PGHOST=pg PGUSER=postgres; "
                 "echo \"rows $(psql -d app -Atc \"select count(*) || ' ' || coalesce(min(n), 0) || ' ' || coalesce(max(n), 0) from acks\")\""]}
json.dump({"changes": [{"op": "put", "kind": "workload", "name": "pg-check", "fields": f}]}, open(sys.argv[2], "w"))
PY
putB $RD/check.json 644 <"$WORK/check.json" || fail "copying the check job"
sshB "sudo -n nextgen apply -f $RD/check.json --tenant $T --no-wait" >/dev/null 2>&1 || fail "applying the check job"
end=$((SECONDS + 300)) ROWS=""
until ROWS=$(sshB "sudo -n nextgen logs workload pg-check --tenant $T" 2>/dev/null | sed -n 's/^rows //p' | tail -1) && [ -n "$ROWS" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the check job printed no rows in 300 s: $(sshB "sudo -n nextgen view workload pg-check --tenant $T" 2>&1 | tail -5)"
	sleep 3
done
read -r CNT MIN K <<EOF
$ROWS
EOF
[ "$CNT" = "$K" ] && [ "$MIN" = 1 ] || fail "the table has $CNT rows from $MIN to $K: a gap"
# A run that ended after D.7's and before A's agent stopped is the newest: N1 and N2 are then
# that run's, measured the same way from the journal and samples copied in D.8.
case $MF in "${B7:0:8}"*) ;; *)
	n12 "$MF"
	say "   pg-data was made from run $RUN7's backup, which ended after D.7's: for it N1 = $N1, N2 = $N2"
	;;
esac
[ "$N1" -le "$K" ] && [ "$K" -lt "$N2" ] || fail "K = $K is not in [N1, N2) = [$N1, $N2)"
[ "$K" -lt "$N3" ] || fail "K = $K is not below N3 = $N3"
MF_E=$(hB epoch "$MFAT")
GAP_S=$(secs "$MF_E" "$TLOSS")
say "PASS D.12 the rows are 1 to K with no gap and N1 <= K < N2; rows K+1 to N3 are not there: the gap is stated as a count of rows and as seconds between the backup and the loss (rows 1 to $K, $N1 <= $K < $N2; rows $((K + 1)) to $N3 lost: $((N3 - K)) rows, $GAP_S s from the backup's time to the writer's last acknowledged row on A)"

# ======================================================================================
step "D.13 the lift names the writer; the writer signs in and goes on from K+1"
TL0=$(now)
OUT=$(sshB "sudo -n nextgen plan -f /var/lib/nextgen-restore/lift.root.home.json --tenant $T" 2>&1)
need "pg-writer" "the plan of the lift"
LPLAN=$(say "$OUT" | grep -m2 -E 'pg-writer|hold' | sed 's/^ *//' | tr '\n' ';' | cut -c1-200)
sshB "sudo -n nextgen apply -f /var/lib/nextgen-restore/lift.root.home.json --tenant $T --no-wait" >/dev/null 2>&1 || fail "the lift"
end=$((SECONDS + 300)) FROM="" A1=""
until [ -n "$A1" ]; do
	WL=$(hB wlog pg-writer $T)
	OUT=$(sshB "sudo -n cat $WL 2>/dev/null" 2>/dev/null)
	FROM=$(say "$OUT" | sed -n 's/^writer: from //p' | head -1)
	A1=$(say "$OUT" | sed -n 's/^ack //p' | head -1)
	[ "$SECONDS" -ge "$end" ] && fail "the writer acknowledged nothing in 300 s after the lift: $(say "$OUT" | tail -3)"
	[ -n "$A1" ] || sleep 1
done
TACK=$(now)
[ "$FROM" = "$K" ] && [ "$A1" = $((K + 1)) ] || fail "the writer went on from $FROM with row $A1; K = $K"
say "   the plan of the lift: $LPLAN"
say "PASS D.13 the plan of the lift names the writer; after the lift it signs in with the adopted password and goes on from K+1 (\"writer: from $FROM\", then ack $A1)"

# ======================================================================================
step "D.14a before backup continue: the store's own backup, pushed by its unit, is refused, and the store's repository keeps its count"
# B's store backup turned on as A's was: the same repository, credential and authority. Its timer
# is stopped first, so that only the runs started here push.
OUT=$(onB 2>&1 <<EOF
set -e
systemctl stop nextgen-backup.timer
install -m 600 $RD/cred /etc/nextgen/backup.cred
install -m 644 $RD/ca.pem /etc/nextgen/backup-ca.pem
printf 'NEXTGEN_BACKUP_TARGET=\nNEXTGEN_BACKUP_REPO=%s\nNEXTGEN_BACKUP_CREDENTIAL=/etc/nextgen/backup.cred\nNEXTGEN_BACKUP_CA=/etc/nextgen/backup-ca.pem\n' "$STORE_REPO" >/etc/nextgen/backup.env
chmod 600 /etc/nextgen/backup.env
echo written
EOF
)
need written "turning B's store backup on"
read -r SN0 SB0 ST0 <<EOF
$(hB scount $RD/recovery.key)
EOF
[ -n "$SB0" ] && [ "$SN0" -ge 1 ] 2>/dev/null || fail "the store's repository: $SN0 backups, newest $SB0"
r=$(hB diag pg-data $T R0308)
SAID=$(say "$r" | cut -d' ' -f3- | python3 -I -c 'import json, sys; print(json.loads(sys.stdin.read()).get("store", ""))')
case $ST0 in *"store=$SAID"*) ;; *) fail "the store's newest backup $SB0 is not tagged with A's store $SAID: $ST0" ;; esac
S14=$(hB now)
S14=${S14%%.*}
sshB "sudo -n systemctl start nextgen-backup.service" >/dev/null 2>&1 && fail "B's store backup unit ended well before backup continue"
OUT=$(sshB "sudo -n journalctl -u nextgen-backup.service --since @$S14 --no-pager -o cat" 2>&1)
need "nothing was sent" "B's store backup unit"
need "was written by store $SAID" "B's store backup unit"
need "nextgen backup continue --store $SAID" "B's store backup unit"
REFUSAL=$(say "$OUT" | grep -m1 'nothing was sent' | sed 's/^.*the backup did not leave the machine: //' | cut -c1-240)
OUT=$(sshB "sudo -n cat /var/lib/nextgen/server/backup.last" 2>&1)
need '"ok":false' "B's backup.last"
need "was written by store $SAID" "B's backup.last"
read -r SN1 SB1 ST1 <<EOF
$(hB scount $RD/recovery.key)
EOF
[ "$SN1" = "$SN0" ] && [ "$SB1" = "$SB0" ] || fail "the store's repository went from $SN0 backups (newest $SB0) to $SN1 (newest $SB1): B's store wrote into A's store repository"
say "   the unit's line: $REFUSAL"
say "PASS D.14a before backup continue: the store's own backup, pushed by its unit, is refused, and the store's repository keeps its count ($SN0 backups, the newest ${SB0:0:8} tagged A's store $SAID, before and after; backup.last on B says not ok, with the line)"

# ======================================================================================
step "D.14 backup continue: before it [other-writer] was open and nothing was sent"
r=$(hB diag pg-data $T R0308)
case $r in "open "*) ;; *) fail "R0308 is not open on pg-data before backup continue: $r" ;; esac
AID=$(say "$r" | cut -d' ' -f3- | python3 -I -c 'import json, sys; print(json.loads(sys.stdin.read()).get("store", ""))')
C0=$(hB count $RD/recovery.key)
sshB "sudo -n journalctl -u nextgen-agent --since @$B10 --no-pager -o cat" | grep -q 'backup run .* started' && fail "B's agent ran a backup before backup continue"
[ "${C0%% *}" = "${C%% *}" ] || fail "the target held ${C%% *} backups of pg-data at the restore and ${C0%% *} now"
OUT=$(sshB "sudo -n nextgen backup continue --store $AID" 2>&1) || fail "backup continue: $OUT"
need "pg-data" "backup continue's plan"
end=$((SECONDS + 3 * PERIOD + 60))
while :; do
	NB=$(hB field volume_backup pg-data $T newest)
	r=$(hB diag pg-data $T R0308)
	[ -n "$NB" ] && [ "$NB" != "$MF" ] && case $r in "open "*) false ;; *) true ;; esac && break
	[ "$SECONDS" -ge "$end" ] && fail "after backup continue: newest ${NB:-none}, R0308 $r"
	sleep 3
done
C1=$(hB count $RD/recovery.key)
[ "${C1%% *}" = $((${C0%% *} + 1)) ] || [ "${C1%% *}" -gt "${C0%% *}" ] || fail "the target holds ${C1%% *} backups of pg-data after backup continue, ${C0%% *} before"
say "   before: R0308 open, naming store $AID; the target held ${C0%% *} backups of pg-data and B's agent had run none. backup continue's plan: $(say "$OUT" | grep -m1 'lets' | cut -c1-160)"
say "PASS D.14 backup continue: B's first backup is good; before it, [other-writer] was open and nothing was sent (B's backup ${NB:0:12}...; R0308 ${r%% *}; the target now holds ${C1%% *})"

# ======================================================================================
step "D.14b after backup continue: the store's own backup is good, tagged with B's store, and the count goes up by one"
S14=$(hB now)
S14=${S14%%.*}
sshB "sudo -n systemctl start nextgen-backup.service" >/dev/null 2>&1 || fail "B's store backup unit failed after backup continue: $(sshB "sudo -n journalctl -u nextgen-backup.service --since @$S14 --no-pager -o cat" 2>&1 | tail -3)"
OUT=$(sshB "sudo -n journalctl -u nextgen-backup.service --since @$S14 --no-pager -o cat" 2>&1)
need "pushed backup" "B's store backup unit"
BSTORE=$(say "$OUT" | sed -n 's/.*; tagged store \([0-9a-f-]*\);.*/\1/p' | head -1)
[ -n "$BSTORE" ] && [ "$BSTORE" != "$SAID" ] || fail "the push names store \"$BSTORE\"; A's is $SAID"
read -r SN2 SB2 ST2 <<EOF
$(hB scount $RD/recovery.key)
EOF
[ "$SN2" = $((SN0 + 1)) ] || fail "the store's repository holds $SN2 backups after backup continue, $SN0 before"
case $ST2 in *"store=$BSTORE"*) ;; *) fail "the store's newest backup $SB2 is not tagged with B's store $BSTORE: $ST2" ;; esac
OUT=$(sshB "sudo -n cat /var/lib/nextgen/server/backup.last" 2>&1)
need '"ok":true' "B's backup.last"
say "PASS D.14b after backup continue: the store's own backup is good, tagged with B's store, and the count goes up by one ($SN0 to $SN2; the newest ${SB2:0:8} tagged store $BSTORE, A's was $SAID; backup.last on B says ok)"

# ======================================================================================
step "D.15 the time to recover"
P1=$(sed -n 's/^   step 1 took \([0-9.]*\) s/\1/p' "$WORK/restore-fresh.out")
P2=$(sed -n 's/^   step 2 took \([0-9.]*\) s/\1/p' "$WORK/restore-fresh.out")
P3=$(sed -n 's/^   step 3 took \([0-9.]*\) s/\1/p' "$WORK/restore-fresh.out")
P4=$(sed -n 's/^   step 4 took \([0-9.]*\) s/\1/p' "$WORK/restore-fresh.out")
P5=$(sed -n 's/^   step 5 took \([0-9.]*\) s/\1/p' "$WORK/restore-fresh.out")
P6=$(sed -n 's/^   step 6 took \([0-9.]*\) s/\1/p' "$WORK/restore-fresh.out")
RATE=$(grep -m1 "restore run .* of home/pg-data: done" <(sshB "sudo -n journalctl -u nextgen-agent --since @$B10 --no-pager -o cat") | sed 's/^.*: done: //' | cut -c1-160)
say "   restore-fresh.sh, steps 1 to 6: $(secs "$T10" "$T11") s; the check job, the lift's plan and apply: $(secs "$T11" "$TL0") s and $(secs "$TL0" "$TACK") s to the writer's first row"
say "   the node's restore: $RATE"
say "PASS D.15 the time to recover, from the install's first line to the writer's first acknowledged row, with each part's seconds ($(secs "$T10" "$TACK") s from restore-fresh.sh's first line: fetch $P1 s, install $P2 s, tenants and adoption $P3 s, apply --recover $P4 s, the volume made and pg ready $P5 s, the checks $P6 s, the row check and the lift's plan $(secs "$T11" "$TL0") s, the lift to the first row $(secs "$TL0" "$TACK") s)"

STEP=end
PASSED=1
say ""
say "lose-the-machine.sh: $([ "$MODE" = all ] && say "D.0 to D.15" || say "D.1 to D.15") passed, with D.14a and D.14b. A was destroyed; B holds the restored cluster, the target and the volume group $VG: give it back fresh"
