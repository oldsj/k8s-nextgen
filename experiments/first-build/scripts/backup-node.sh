#!/usr/bin/env bash
# backup-node.sh: the node takes a backup of a volume (plans/lose-the-machine.md, slice L3 and
# "Build log: L3"). On a real node, with `nextgen agent backup`, which runs one backup with the
# code the agent runs for an order and needs no control plane.
#
#   BACKUP_SSH="ssh -F CONFIG HOST" BACKUP_VG=VG scripts/backup-node.sh [restore]
#
# With `restore` it runs slice L5 in place of L3's steps: the node makes a volume from a backup
# ("Build log: L5"). Until L6 has the control plane send a restore order, the agent is given one
# through its test hook (NEXTGEN_TEST_HOOKS=1 and NEXTGEN_TEST_RESTORE_ORDERS, a file in the work
# folder that holds the order, with its key and credential, for the volume home/pg-data); the
# rest is the real path: the server's Assign, the agent's restore, the instance's start or its
# R0112. `nextgen agent restore`, the root command, runs the same code by hand.
#
# BACKUP_SSH is the command that runs a shell on a test machine (root or passwordless sudo;
# Linux with runsc, skopeo, umoci and lvm2, as scripts/stage4-vm.sh install leaves it). Without
# it the script says SKIP and exits 0. It is never the standing install: the inside part refuses
# on a machine marked live (/etc/nextgen/live) or where a nextgen server or agent runs. It never
# creates, starts or stops a machine. Its name is never printed.
#
# On the laptop it builds the Linux binary, copies it and itself to /var/tmp/nextgen-backup-node
# on the machine and runs itself there as root (BACKUP_INSIDE=1). There it starts a server and
# an agent by hand in a work folder, a tenant home with examples/postgres's pg on a 256 MiB
# Pinned volume pg-data and its writer, which prints "ack N" only after row N commits, and the
# backup target: restic's REST server on loopback, append-only, private repositories, with a
# credential that may write and not delete. restic is the distribution's (installed when
# missing, as install.sh install --backup does); the REST server is its release binary, checked
# against the hash below and kept, with the Postgres image, in /var/tmp/nextgen-backup-node-cache
# between runs (remove it by hand when done with the script).
#
# BACKUP_VG names a volume group on the machine to use; the script removes only the logical
# volumes it made there. Without it the script makes one on a loop device over a sparse file of
# BACKUP_VG_MIB (default 1024) in its work folder, and removes it after.
# BACKUP_MEASURE_MIB=N (default 0, off) also measures, once, the time and bytes of a first and a
# second backup of a volume with N MiB of random data in it (the group needs about 1.4 N free).
#
# What it relies on from nextgen, beyond scripts/restore-hold.sh's list: `agent backup`, its
# records in DIR/backup-runs-by-hand, its lines in DIR/log, the snapshot's name ngsnap-ID and its
# mount under /run/nextgen/backup, and `backup try list|restore` (slice L0b).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-backup-node
RS_VER=0.15.0
RS_SHA_amd64=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007
RS_SHA_arm64=1ed250ee1cc6229ca0d22085616292233d9714d4820bf5e4c37e1b29fc4de8ea
IMAGE=docker.io/library/postgres:17.12-alpine3.25

# ---- the laptop's half ----
if [ "${BACKUP_INSIDE:-0}" != 1 ]; then
	MODE=${1:-backup}
	case $MODE in backup | restore) ;; *) say "usage: scripts/backup-node.sh [restore]" >&2; exit 1 ;; esac
	[ -n "${BACKUP_SSH:-}" ] || { say "SKIP backup-node: BACKUP_SSH is not set: no test machine"; exit 0; }
	H=$BACKUP_SSH
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $($H uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) say "FAIL: the machine named by BACKUP_SSH does not answer, or is neither amd64 nor arm64" >&2; exit 1 ;;
	esac
	W=$(mktemp -d "${TMPDIR:-/tmp}/backup-node.XXXXXX")
	BINL=$W/nextgen-linux-$ARCH
	if [ -n "${NEXTGEN_LINUX:-}" ]; then
		cp "$NEXTGEN_LINUX" "$BINL" || { say "FAIL: NEXTGEN_LINUX" >&2; exit 1; }
	else
		(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build for linux/$ARCH" >&2; exit 1; }
	fi
	EX=$ROOT/examples/postgres
	$H "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chmod 755 $RD && \$S chown -R \$(id -u) $RD" &&
		$H "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		$H "cat > $RD/backup-node.sh" <"$0" &&
		$H "cat > $RD/postgres.json" <"$EX/postgres.json" &&
		$H "cat > $RD/writer.json" <"$EX/writer.json" || { say "FAIL: copying to the machine" >&2; rm -rf "$W"; exit 1; }
	rm -rf "$W"
	say "running on the machine named by BACKUP_SSH ($ARCH), in $RD"
	$H "$SU \$S env BACKUP_INSIDE=1 BACKUP_MODE=$MODE NEXTGEN=$RD/bin/nextgen TMPDIR=$RD BACKUP_VG=${BACKUP_VG:-} BACKUP_VG_MIB=${BACKUP_VG_MIB:-1024} BACKUP_MEASURE_MIB=${BACKUP_MEASURE_MIB:-0} bash $RD/backup-node.sh"
	rc=$?
	if [ "$rc" = 0 ]; then
		$H "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
	else
		say "kept $RD on the machine, with the run's work folder; remove it with: sudo rm -rf $RD" >&2
	fi
	exit $rc
fi

# ---- on the machine, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
for t in runsc skopeo umoci lvcreate losetup python3 curl chroot findmnt; do
	command -v $t >/dev/null 2>&1 || { say "FAIL: needs $t (scripts/stage4-vm.sh install, and lvm2)" >&2; exit 1; }
done
pgrep -f 'nextgen.* (agent|server|gateway) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server, agent or gateway is running on this machine" >&2; exit 1; }
if ! command -v restic >/dev/null 2>&1; then
	DEBIAN_FRONTEND=noninteractive apt-get install -y -q restic >/dev/null 2>&1 || { say "FAIL: restic is not installed and apt-get install restic failed" >&2; exit 1; }
	say "installed restic from the distribution (as install.sh install --backup does)"
fi
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent

KEEP=/var/tmp/nextgen-backup-node-cache
CACHE=$KEEP/images
TMPROOT=${TMPDIR:-/tmp}
WORK=$(mktemp -d "${TMPROOT%/}/node.XXXXXX")
chmod 755 "$WORK"
BIN=$NEXTGEN NODE=node-a T=home MODE=${BACKUP_MODE:-backup}
ORDERS=$WORK/restore-orders.json HOOKS=""
[ "$MODE" = restore ] && HOOKS="NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_RESTORE_ORDERS=$ORDERS"
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens KEY=$WORK/main.secrets.key
STEP=setup PID="" NPID="" RSPID="" PGPID="" SAMPLER="" PASSED=0 OUT="" CODE=0 LOOP="" VG=${BACKUP_VG:-} LVS0=""
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work folder kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p m
	[ -n "$RSPID" ] && kill -CONT "$RSPID" 2>/dev/null
	for p in $SAMPLER $PGPID $NPID $PID $RSPID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	pkill -9 -f "restic .*--host nextgen" 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	for m in $(findmnt -rn -o TARGET | grep -E "^(/run/nextgen/backup|$WORK)/" | sort -r); do umount "$m" 2>/dev/null || umount -l "$m"; done
	if [ -n "$VG" ]; then
		for p in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null | grep '^ *ngsnap-'); do lvremove -qq -y "$VG/$p" >/dev/null 2>&1; done
		for p in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null); do
			case " $LVS0 " in *" $p "*) continue ;; esac
			lvremove -qq -y "$VG/$p" >/dev/null 2>&1 || say "could not remove the logical volume $VG/$p"
		done
	fi
	if [ -n "$LOOP" ]; then
		vgremove -qq -y "$VG" >/dev/null 2>&1
		pvremove -qq -y "$LOOP" >/dev/null 2>&1
		losetup -d "$LOOP"
	fi
	rm -rf --one-file-system /run/nextgen/backup 2>/dev/null
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

nx() { # nx WANT ARGS...
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
vf() { nx 0 view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
waitv() { # waitv SECS NAME FIELD WANT
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && { nx any view workload "$2" --tenant $T; fail "$2: $3 is \"$got\" after $1 s, want \"$4\": $(say "$OUT" | tail -6)"; }
		sleep 0.5
	done
}
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
acked() { sed -n 's/^ack //p' "$WLOG" 2>/dev/null | tail -1; }
now_ms() { date +%s%3N; }
snaps() { lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ' | grep '^ngsnap-'; }
bmounts() { findmnt -rn -o TARGET | grep '^/run/nextgen/backup' ; }
# backup [ARGS...]: one `agent backup` of pg-data; its output in OUT, its exit in CODE.
backup() {
	OUT=$("$BIN" agent backup --volume-group "$VG" --volume $T/pg-data --repo "$REPO" --credential "$CRED" --secret-key "$KEY" \
		--store "$STORE" --dir "$A" "$@" 2>&1)
	CODE=$?
}
bid() { say "$OUT" | sed -n 's/.*: done: backup \([0-9a-f]*\) taken .*/\1/p'; }
badded() { say "$OUT" | sed -n 's/.*, \([0-9]*\) bytes added,.*/\1/p'; }
try() { # try OP ARGS...: nextgen backup try against pg-data's repository
	local op=$1
	shift
	OUT=$("$BIN" backup try "$op" --restic "$(command -v restic)" --repo "$REPO" --credential "$CRED" --secret-key "$KEY" --tenant root/$T --volume pg-data --cache "$WORK/rcache" "$@" 2>&1)
	CODE=$?
}

say "running on $(uname -s) $(uname -m); $(restic version | cut -d' ' -f1-2); runsc $(runsc --version 2>&1 | sed -n 's/^runsc version //p' | head -1)"

# The target: rest-server, checked against its release's hash.
mkdir -p "$KEEP" "$CACHE"
RS=$KEEP/rest-server-$RS_VER
if [ ! -x "$RS" ]; then
	case $(uname -m) in x86_64) A_=amd64 ;; aarch64) A_=arm64 ;; *) fail "no rest-server for $(uname -m)" ;; esac
	eval "want=\$RS_SHA_$A_"
	curl -fsSL -o "$WORK/rs.tgz" "https://github.com/restic/rest-server/releases/download/v$RS_VER/rest-server_${RS_VER}_linux_$A_.tar.gz" || fail "downloading rest-server $RS_VER"
	[ "$(sha256sum "$WORK/rs.tgz" | cut -d' ' -f1)" = "$want" ] || fail "rest-server $RS_VER's tarball does not have the pinned SHA-256"
	tar -xzf "$WORK/rs.tgz" -C "$WORK" && install -m 755 "$WORK/rest-server_${RS_VER}_linux_$A_/rest-server" "$RS" || fail "unpacking rest-server"
	say "rest-server $RS_VER downloaded, its SHA-256 the pinned one"
fi
RUSER=node-a
RPASS=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
umask 077
printf '%s:{SHA}%s\n' "$RUSER" "$(printf %s "$RPASS" | openssl dgst -binary -sha1 | base64)" >"$WORK/htpasswd"
printf '%s:%s\n' "$RUSER" "$RPASS" >"$WORK/cred"
printf '%s:%s\n' "$RUSER" "wrong-$RPASS" >"$WORK/cred-wrong"
umask 022
CRED=$WORK/cred
RPORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
mkdir -p "$WORK/target"
"$RS" --listen "127.0.0.1:$RPORT" --path "$WORK/target" --append-only --private-repos --htpasswd-file "$WORK/htpasswd" >"$WORK/rest-server.log" 2>&1 &
RSPID=$!
REPO=http://127.0.0.1:$RPORT/$RUSER/root-$T-pg-data
STORE=$(cat /proc/sys/kernel/random/uuid)

# The volume group.
if [ -z "$VG" ]; then
	truncate -s "${BACKUP_VG_MIB}M" "$WORK/vg.img" && LOOP=$(losetup --show -f "$WORK/vg.img") || fail "making a loop device"
	VG=ngbackupnode$$
	pvcreate -qq "$LOOP" && vgcreate -qq "$VG" "$LOOP" || fail "making the volume group on $LOOP"
	say "the volume group $VG on a loop device, ${BACKUP_VG_MIB} MiB"
fi
vgs "$VG" >/dev/null 2>&1 || fail "no volume group $VG"
LVS0=$(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ' | tr '\n' ' ')

# The image, into the run's cache.
t=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
if ! grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$CACHE/index.json" 2>/dev/null; then
	skopeo copy "docker://$IMAGE" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 ||
		skopeo copy "docker://mirror.gcr.io/library/${IMAGE#docker.io/library/}" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "pulling $IMAGE: $(tail -2 "$WORK/pull.out")"
	say "image $IMAGE pulled into the run's cache"
fi

# The server, the agent, pg on pg-data of 256 MiB, and the writer.
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$KEY" --listen-tls 127.0.0.1:0 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.tls-addr" ] && [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1)); [ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
PIN=$("$BIN" authority --dir "$D" --secret-key "$KEY") || fail "nextgen authority: $PIN"
startagent() {
	env $HOOKS NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "https://$(cat "$D/nextgen.tls-addr")" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" --volume-group "$VG" >>"$A.out" 2>&1 &
	NPID=$!
}
startagent
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/backup-node.sh"}}]}' $T >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
nx 0 secret generate pg password --tenant $T
python3 -I - "$RD/postgres.json" "$WORK/pg.json" <<'PY' || fail "writing pg's changeset"
import json, sys
c = json.load(open(sys.argv[1]))
keep = []
for ch in c["changes"]:
    if ch["name"] == "pg-data":
        ch["fields"]["size"] = "256Mi"
        keep.append(ch)
    elif ch["name"] == "pg":
        keep.append(ch)
json.dump({"changes": keep}, open(sys.argv[2], "w"))
PY
nx 0 apply -f "$WORK/pg.json" --tenant $T
waitv 300 pg ready ready
nx 0 apply -f "$RD/writer.json" --tenant $T
waitv 120 pg-writer ready ready
WLOG=$A/exec/$(eid pg-writer)/log
GPG=$(vf pg instance.generation) GW=$(vf pg-writer instance.generation)
i=0
until [ "$(acked)" -ge 50 ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 120 ] && fail "the writer acknowledged \"$(acked)\" rows in 120 s"; sleep 1; done
nx 0 get volume pg-data --tenant $T --field id
VID=$OUT
lvs "$VG/ngv-$VID" >/dev/null 2>&1 || fail "no logical volume ngv-$VID in $VG"
say "pg on pg-data (256 MiB, ngv-$VID in $VG) and its writer run; acknowledged $(acked); the target listens on loopback, append-only"

if [ "$MODE" = restore ]; then
	# ---- slice L5: the node makes a volume from a backup ----
	# rkey HEXKEY|"" : the repository key of home/pg-data under the root key (with ""), or the
	# given 64 hex digits, and its identifier, as internal/secrets derives and names them.
	rkey() {
		python3 -I - "$KEY" root/$T pg-data "${1:-}" <<'PY'
import hashlib, hmac, struct, sys
def hkdf(ikm, info, n=32):
    prk = hmac.new(b"\0" * 32, ikm, hashlib.sha256).digest()
    out, t, i = b"", b"", 1
    while len(out) < n:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest()
        out, i = out + t, i + 1
    return out[:n]
if sys.argv[4]:
    k = bytes.fromhex(sys.argv[4])
else:
    root = bytes.fromhex(open(sys.argv[1]).read().strip())
    base = hkdf(root, b"nextgen backup repositories v1")
    p, n = sys.argv[2].encode(), sys.argv[3].encode()
    k = hkdf(base, b"volume\0" + struct.pack(">H", len(p)) + p + struct.pack(">H", len(n)) + n)
print(k.hex(), hashlib.sha256(b"nextgen backup repository key id\0" + k).hexdigest()[:16])
PY
	}
	# orders ADDRESS HEXKEY: the test hook's restore order for home/pg-data, newest backup.
	orders() {
		umask 077
		python3 -I - "$1" "$RUSER" "$RPASS" "$2" "$ORDERS" <<'PY'
import json, sys
a, u, p, k, f = sys.argv[1:6]
json.dump({"home/pg-data": {"repository": {"address": a, "username": u, "password": p, "ca_pem": "", "key": k}, "backup": "newest"}}, open(f + ".tmp", "w"))
PY
		mv "$ORDERS.tmp" "$ORDERS"
		umask 022
	}
	# manifest DIR: every entry under DIR and DIR itself: path, owner, mode, type, and a regular
	# file's SHA-256 (a link's target), sorted.
	manifest() {
		python3 -I - "$1" <<'PY'
import hashlib, os, stat, sys
root = sys.argv[1]
def ent(p):
    st = os.lstat(p)
    h = "-"
    if stat.S_ISREG(st.st_mode):
        with open(p, "rb") as f:
            h = hashlib.file_digest(f, "sha256").hexdigest()
    elif stat.S_ISLNK(st.st_mode):
        h = "link:" + os.readlink(p)
    return "%s %d:%d %04o %o %s" % (os.path.relpath(p, root), st.st_uid, st.st_gid, stat.S_IMODE(st.st_mode), stat.S_IFMT(st.st_mode) >> 12, h)
out = [ent(root)]
for d, dirs, files in os.walk(root):
    for n in dirs + files:
        out.append(ent(os.path.join(d, n)))
print("\n".join(sorted(out)))
PY
	}
	apply_changes() { # apply_changes JSON-CHANGES...: one changeset in tenant home
		local s="" c
		for c in "$@"; do s="$s${s:+,}$c"; done
		printf '{"changes":[%s]}' "$s" >"$WORK/cs.json"
		nx 0 apply -f "$WORK/cs.json" --tenant $T
	}
	del() { printf '{"op":"delete","kind":"%s","name":"%s"}' "$1" "$2"; }
	VOLJ='{"op":"put","kind":"volume","name":"pg-data","fields":{"class":"pinned","size":"256Mi"}}'
	HOLDJ='{"op":"put","kind":"workload","name":"holder","fields":{"image":"'$IMAGE'","user":"70:70","command":["sleep","1000000"],"memory":"64Mi","mounts":[{"volume":"pg-data","path":"/var/lib/postgresql/data"}]}}'
	PGJ=$(python3 -I -c 'import json, sys; c = json.load(open(sys.argv[1])); print(json.dumps([x for x in c["changes"] if x["name"] == "pg"][0]))' "$WORK/pg.json")
	gone() { # gone EID SECS: no process of the execution EID is left
		local i=0
		while pgrep -f "$1" >/dev/null 2>&1; do i=$((i + 1)); [ $i -ge $(($2 * 10)) ] && fail "the execution $1 still runs after $2 s"; sleep 0.1; done
	}
	tags() { lvs --noheadings -o lv_tags "$VG/ngv-$1" 2>/dev/null | tr -d ' '; }
	aside() { # aside VID: wait for the deleted volume to be set aside, or never made
		local i=0
		while lvs "$VG/ngv-$1" >/dev/null 2>&1; do i=$((i + 1)); [ $i -ge 300 ] && fail "the volume ngv-$1 was not set aside in 30 s"; sleep 0.1; done
	}
	# A new pg-data with a workload; its identity in NVID.
	newvol() { apply_changes "$VOLJ" "$1"; nx 0 get volume pg-data --tenant $T --field id; NVID=$OUT; }
	nostart() { # nostart NAME: the workload's instance has no supervisor or sandbox on the node and is not ready
		local iid p
		iid=$(vf "$1" instance.id)
		[ -n "$iid" ] || fail "$1 has no instance"
		# The image may be pulled and unpacked meanwhile; a supervisor or runsc is a start.
		p=$(pgrep -af "$iid" | grep -E 'nextgen supervise|runsc' | grep -v pgrep)
		[ -z "$p" ] || fail "$1's instance $iid has a supervisor or a sandbox on the node: $(say "$p" | head -2 | cut -c1-200)"
		[ "$(vf "$1" ready)" != ready ] || fail "$1 is ready"
	}
	r0112() { # r0112 NAME WORDS: R0112 opens on NAME and its line holds WORDS
		local i=0
		while :; do
			nx 0 view workload "$1" --tenant $T
			has R0112 && has "$2" && return 0
			i=$((i + 1)); [ $i -ge 120 ] && fail "no R0112 with \"$2\" on $1 within 120 s: $OUT"
			sleep 1
		done
	}
	RKEY=$(rkey) RKID=${RKEY#* } RKEY=${RKEY% *}
	"$BIN" backup key check --secret-key "$KEY" --tenant root/$T --volume pg-data | grep -q "repository key $RKID " || fail "this script's derivation of the repository key differs from nextgen's"

	step "L5.1 a volume made from a backup"
	# pg is stopped first, so that the volume holds still: the backup's snapshot and the manifest
	# below are then the same files.
	EW=$(eid pg-writer) EP=$(eid pg)
	apply_changes "$(del workload pg-writer)"
	gone "$EW" 60
	apply_changes "$(del workload pg)"
	gone "$EP" 90
	KQ=$(acked)
	SRC=$A/volumes/$VID/data
	[ -f "$SRC/PG_VERSION" ] && [ ! -e "$SRC/postmaster.pid" ] || fail "pg-data is not a cleanly stopped Postgres: $(ls "$SRC" | head -20 | tr '\n' ' ')"
	manifest "$SRC" >"$WORK/m0" || fail "the manifest of pg-data"
	N0=$(wc -l <"$WORK/m0") B0=$(du -sb "$SRC" | cut -f1)
	backup
	[ "$CODE" = 0 ] || fail "agent backup exited $CODE: $OUT"
	IDA=$(bid)
	[ -n "$IDA" ] || fail "agent backup named no backup: $OUT"
	apply_changes "$(del volume pg-data)"
	aside "$VID"
	say "   pg and its writer stopped at acknowledged row $KQ; the manifest of pg-data: $N0 entries, $B0 bytes; backup ${IDA:0:8} taken; pg-data deleted, set aside as $VG/ngv-aside-$VID"
	orders "$REPO" "$RKEY"
	n0=$(wc -l <"$A/log")
	newvol "$HOLDJ"
	VID2=$NVID
	waitv 300 holder ready ready
	TG=$(tags "$VID2")
	case ",$TG," in *",nextgen.name=$T/pg-data,"*) ;; *) fail "ngv-$VID2 is not labelled $T/pg-data: $TG" ;; esac
	case ",$TG," in *",nextgen.from=$IDA,"*) ;; *) fail "ngv-$VID2 does not name the backup $IDA: $TG" ;; esac
	case $TG in *nextgen.restoring=*) fail "ngv-$VID2 still carries the mark of a restore: $TG" ;; esac
	manifest "$A/volumes/$VID2/data" >"$WORK/m1" || fail "the manifest of the restored volume"
	cmp -s "$WORK/m0" "$WORK/m1" || fail "the restored volume differs from the snapshot: $(diff "$WORK/m0" "$WORK/m1" | head -6)"
	# The run's report (what Report.backups carries) is in the agent's log line: the record is let
	# go once reported and no longer ordered.
	RATE=$(tail -n +$((n0 + 1)) "$A/log" | grep -m1 "restore run .* of $T/pg-data: done:")
	[ -n "$RATE" ] || fail "the agent's log has no line of the restore: $(tail -n +$((n0 + 1)) "$A/log" | head -5)"
	case $RATE in *"made from backup ${IDA:0:8} taken "*" by store $STORE; "*) ;; *) fail "the restore's line does not name the backup and its store: $RATE" ;; esac
	EH=$(eid holder)
	apply_changes "$(del workload holder)" "$PGJ" # one changeset: a volume is attached by one workload
	gone "$EH" 60
	waitv 300 pg ready ready
	PLOG=$A/exec/$(eid pg)/log
	grep -qE 'init process complete|initdb|creating directory' "$PLOG" && fail "pg made a new database on the restored volume: $(grep -m2 -E 'init|creating' "$PLOG")"
	apply_changes "$(python3 -I -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))["changes"][0]))' "$RD/writer.json")"
	waitv 120 pg-writer ready ready
	WLOG=$A/exec/$(eid pg-writer)/log
	i=0
	until FROM=$(sed -n 's/^writer: from //p' "$WLOG" | head -1) && [ -n "$FROM" ] && [ -n "$(acked)" ]; do i=$((i + 1)); [ $i -ge 60 ] && fail "the writer on the restored pg says nothing: $(tail -3 "$WLOG")"; sleep 1; done
	[ "$FROM" -ge "$KQ" ] && [ "$FROM" -le $((KQ + 1)) ] || fail "the restored table goes to row $FROM; the last acknowledged before the backup was $KQ"
	say "   ngv-$VID2 labelled $T/pg-data and nextgen.from=${IDA:0:8}, no mark left; its $N0 entries have the SHA-256, owner and mode of the snapshot's, the data directory's own included; the run done, tagged by store $STORE"
	say "   pg started on it with no initdb: \"$(grep -m1 -E 'database system was|ready to accept' "$PLOG" | sed 's/^.*LOG: *//')\"; the writer goes on from row $FROM (the last acknowledged before the backup: $KQ), now at $(acked)"
	say "PASS L5.1 a volume made from a backup: every file has the SHA-256, owner and mode it had in the snapshot, and Postgres starts on it"

	step "L5.6 the restore's rate"
	say "   $(say "$RATE" | sed 's/^.*: done: //')"
	RB=$(say "$RATE" | sed -n 's/.*; \([0-9]*\) bytes in .*/\1/p') RS_=$(say "$RATE" | sed -n 's/.* checked in \([0-9.]*\) s .*/\1/p')
	[ -n "$RB" ] && [ -n "$RS_" ] || fail "the restore's line names no bytes and seconds: $RATE"
	say "PASS L5.6 the restore's rate is written down: bytes, seconds ($RB bytes in $RS_ s, a 256 MiB volume, the target on loopback)"

	step "L5.2 the agent is killed half way"
	EW=$(eid pg-writer) EP=$(eid pg)
	apply_changes "$(del workload pg-writer)" "$(del workload pg)"
	gone "$EW" 60
	gone "$EP" 90
	apply_changes "$(del volume pg-data)"
	aside "$VID2"
	n0=$(wc -l <"$A/log")
	newvol "$HOLDJ"
	VID3=$NVID
	# The target is stopped once the half-made volume is there, so that restic's restore waits;
	# the agent is killed while it does.
	i=0
	until case $(tags "$VID3") in *nextgen.restoring=*) true ;; *) false ;; esac; do
		i=$((i + 1)); [ $i -ge 1200 ] && fail "no half-made ngv-$VID3 within 60 s: $(tail -n +$((n0 + 1)) "$A/log" | tail -3)"
		sleep 0.05
	done
	kill -STOP "$RSPID"
	i=0 RR=""
	until RR=$(pgrep -f "restic restore " | head -1) && [ -n "$RR" ]; do
		i=$((i + 1)); [ $i -ge 300 ] && fail "restic's restore never started in 30 s"
		sleep 0.1
	done
	sleep 1
	nostart holder
	kill -9 "$NPID"; wait "$NPID" 2>/dev/null
	i=0
	while kill -0 "$RR" 2>/dev/null; do i=$((i + 1)); [ $i -ge 50 ] && fail "restic $RR still runs 5 s after the agent was killed"; sleep 0.1; done
	TG=$(tags "$VID3")
	case $TG in *nextgen.restoring=*) ;; *) fail "after the kill ngv-$VID3 does not carry the mark: $TG" ;; esac
	case $TG in *nextgen.name=*) fail "after the kill ngv-$VID3 is labelled: $TG" ;; esac
	HALF="ngv-$VID3 marked $(say "$TG" | tr ',' '\n' | grep restoring), unlabelled, restic $RR gone with the agent"
	nostart holder
	kill -CONT "$RSPID"
	startagent
	waitv 300 holder ready ready
	LOGH=$(tail -n +$((n0 + 1)) "$A/log" | grep -m1 "was left half made by run")
	[ -n "$LOGH" ] || fail "the agent's log does not say it found the half-made volume: $(tail -n +$((n0 + 1)) "$A/log" | grep restore | head -5)"
	TG=$(tags "$VID3")
	case ",$TG," in *",nextgen.name=$T/pg-data,"*",nextgen.from=$IDA,"* | *",nextgen.from=$IDA,"*",nextgen.name=$T/pg-data,"*) ;; *) fail "after the restart ngv-$VID3 is not labelled from $IDA: $TG" ;; esac
	case $TG in *nextgen.restoring=*) fail "after the restart ngv-$VID3 still carries the mark: $TG" ;; esac
	manifest "$A/volumes/$VID3/data" >"$WORK/m3" || fail "the manifest after the restart"
	cmp -s "$WORK/m0" "$WORK/m3" || fail "the volume made after the restart differs from the snapshot: $(diff "$WORK/m0" "$WORK/m3" | head -6)"
	say "   at the kill: $HALF; holder had no process and was not ready"
	say "   after the restart: \"$(say "$LOGH" | sed 's/^agent: //' | cut -c1-200)\"; ngv-$VID3 labelled, from ${IDA:0:8}, its $N0 entries those of the snapshot"
	say "PASS L5.2 the agent is killed half way: the instance never started, and after the restart the volume is whole"

	step "L5.3 a wrong key"
	EH=$(eid holder)
	apply_changes "$(del workload holder)" "$(del volume pg-data)"
	gone "$EH" 60
	aside "$VID3"
	WK=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
	WKID=$(rkey "$WK") WKID=${WKID#* }
	orders "$REPO" "$WK"
	newvol "$PGJ"
	VID4=$NVID
	r0112 pg "do not open under this cluster's key (identifier $WKID)"
	LINE=$(say "$OUT" | grep -m1 'the node said')
	lvs "$VG/ngv-$VID4" >/dev/null 2>&1 && fail "a logical volume ngv-$VID4 was made under a wrong key: $(tags "$VID4")"
	nostart pg
	say "   $(say "$LINE" | sed 's/^ *//')"
	say "   no logical volume for the new pg-data ($VID4); pg has no process and is not ready"
	say "PASS L5.3 a wrong key: no volume is ready, no instance started, and R0112 says the key is not the one"

	step "L5.4 no backup at the target"
	apply_changes "$(del workload pg)" "$(del volume pg-data)"
	aside "$VID4"
	orders "http://127.0.0.1:$RPORT/$RUSER/root-$T-nothing" "$RKEY"
	newvol "$PGJ"
	VID5=$NVID
	r0112 pg "the target holds no backup of $T/pg-data"
	LINE=$(say "$OUT" | grep -m1 'the node said')
	lvs "$VG/ngv-$VID5" >/dev/null 2>&1 && fail "a logical volume ngv-$VID5 was made with no backup: $(tags "$VID5")"
	nostart pg
	say "   $(say "$LINE" | sed 's/^ *//')"
	say "   no logical volume for the new pg-data ($VID5); pg has no process and is not ready"
	say "PASS L5.4 no backup at the target: the same, and the line says so"

	step "L5.5 a labelled volume of the same name on the node"
	apply_changes "$(del workload pg)" "$(del volume pg-data)"
	aside "$VID5"
	# By hand, the same code: a labelled home/pg-data that no volume of the store claims.
	OUT=$("$BIN" agent restore --volume-group "$VG" --volume $T/pg-data --size 256Mi --repo "$REPO" --credential "$CRED" --secret-key "$KEY" --dir "$A" 2>&1)
	[ $? = 0 ] || fail "agent restore by hand: $OUT"
	HV=$(say "$OUT" | sed -n "s|.* made $VG/ngv-\([0-9a-f-]*\) from backup.*|\1|p")
	[ -n "$HV" ] || fail "agent restore by hand named no volume: $OUT"
	say "   by hand: $(say "$OUT" | sed 's/^run [^ ]* of //' | cut -c1-200)"
	orders "$REPO" "$RKEY"
	LV0=$(lvs --noheadings -o lv_name "$VG" | tr -d ' ' | sort | tr '\n' ' ')
	newvol "$PGJ"
	VID6=$NVID
	r0112 pg "$VG/ngv-$HV is labelled $T/pg-data"
	LINE=$(say "$OUT" | grep -m1 'the node said')
	[ "$(lvs --noheadings -o lv_name "$VG" | tr -d ' ' | sort | tr '\n' ' ')" = "$LV0" ] || fail "a logical volume was made beside the labelled one: $(lvs --noheadings -o lv_name "$VG" | tr '\n' ' ')"
	case $(tags "$HV") in *nextgen.name=$T/pg-data*) ;; *) fail "the labelled volume changed: $(tags "$HV")" ;; esac
	nostart pg
	OUT=$("$BIN" agent restore --volume-group "$VG" --volume $T/pg-data --size 256Mi --repo "$REPO" --credential "$CRED" --secret-key "$KEY" --dir "$A" 2>&1)
	[ $? = 1 ] || fail "a second agent restore by hand beside the labelled volume did not fail: $OUT"
	case $OUT in *"$VG/ngv-$HV is labelled $T/pg-data"*) ;; *) fail "the second restore by hand does not name the labelled volume: $OUT" ;; esac
	[ "$(lvs --noheadings -o lv_name "$VG" | tr -d ' ' | sort | tr '\n' ' ')" = "$LV0" ] || fail "the second restore by hand made a logical volume"
	say "   $(say "$LINE" | sed 's/^ *//' | cut -c1-330)"
	say "   no logical volume for the new pg-data ($VID6), none other made, ngv-$HV as it was; pg has no process; a second restore by hand refused with the same sentence"
	say "PASS L5.5 a labelled volume of the same name on the node: nothing is made, and the sentence names it"

	STEP=end
	PASSED=1
	say ""
	say "backup-node.sh restore: L5.1 to L5.6 passed"
	exit 0
fi

step "L3.1 a backup while Postgres takes writes"
# The sampler: the writer's last acknowledged row, every 100 ms, with the time.
(while :; do printf '%s %s\n' "$(now_ms)" "$(acked)"; sleep 0.1; done) >"$WORK/samples" &
SAMPLER=$!
sleep 1
K0=$(acked) T0=$(now_ms)
backup
T1=$(now_ms) KE=$(acked)
[ "$CODE" = 0 ] || fail "agent backup exited $CODE: $OUT"
ID1=$(bid) ADD1=$(badded)
[ -n "$ID1" ] || fail "agent backup named no backup: $OUT"
i=0
until [ "$(acked)" -gt "$KE" ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 100 ] && fail "the writer acknowledged nothing after the run"; sleep 0.1; done
K1=$((KE + 1))
sleep 1
kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null; SAMPLER=""
[ -z "$(snaps)" ] || fail "a snapshot is still in $VG after the run: $(snaps)"
[ -z "$(bmounts)" ] || fail "a snapshot is still mounted after the run: $(bmounts)"
STALL=$(awk -v t0="$T0" -v t1="$T1" '$1 >= t0 && $1 <= t1 { if ($2 != last) { if (lt && $1 - lt > m) m = $1 - lt; last = $2; lt = $1 } } END { print m + 0 }' "$WORK/samples")
[ "$KE" -gt "$K0" ] || fail "the writer acknowledged nothing during the run ($K0 before, $KE at its end)"
[ "$STALL" -lt 3000 ] || fail "the writer acknowledged nothing for $STALL ms during the run"
[ "$(vf pg instance.generation)" = "$GPG" ] && [ "$(vf pg-writer instance.generation)" = "$GW" ] || fail "pg or its writer was started again during the run"
[ "$(vf pg ready)" = ready ] || fail "pg is not ready after the run"
try list
[ "$CODE" = 0 ] || fail "backup try list: $OUT"
KID=$("$BIN" backup key check --secret-key "$KEY" | sed -n 's/^key //p')
L1=$(say "$OUT" | grep "^$ID1 ")
for tg in "key=$KID" "store=$STORE" "volume=$T/pg-data"; do
	case ",${L1##*tags=}," in *",$tg,"*) ;; *) fail "the target does not list $ID1 with the tag $tg: $OUT" ;; esac
done
say "   backup ${ID1:0:8} in $(((T1 - T0))) ms, $ADD1 bytes added; the writer went from row $K0 to $KE during the run, its longest pause $STALL ms, pg and the writer at the same generation; no snapshot left in $VG, nothing mounted under /run/nextgen/backup; the target lists it, tagged with the store and the root key's identifier"
say "PASS L3.1 Postgres takes writes; a backup is taken; the snapshot is gone afterwards and the writer never stopped"

step "L3.6 a second backup, a few rows later"
K6=$(acked)
backup
[ "$CODE" = 0 ] || fail "the second agent backup exited $CODE: $OUT"
ID6=$(bid) ADD6=$(badded)
K6b=$(acked)
[ -n "$ADD6" ] && [ "$ADD6" -lt $((16 << 20)) ] || fail "the second backup added $ADD6 bytes, not under 16 MiB: $OUT"
say "   second backup ${ID6:0:8}: $ADD6 bytes added (the first: $ADD1), with rows $K1 to about $K6b written since the first"
say "PASS L3.6 a second backup of a 256 MiB volume with a few changed rows sends under 16 MiB"

step "L3.2 the first backup restored into a scratch directory starts a scratch Postgres"
SCR=$WORK/scratch
umoci unpack --image "$CACHE:$t" "$SCR" >"$WORK/umoci.out" 2>&1 || fail "umoci unpack: $(tail -2 "$WORK/umoci.out")"
R=$SCR/rootfs
PGD=$R/var/lib/postgresql/data
[ -z "$(ls -A "$PGD" 2>/dev/null)" ] || fail "the image's $PGD is not empty"
try restore --id "$ID1" --to "$PGD"
[ "$CODE" = 0 ] || fail "backup try restore: $OUT"
[ -f "$PGD/PG_VERSION" ] || fail "the restore holds no PG_VERSION"
chown 70:70 "$PGD" && chmod 700 "$PGD"
# The copy is as a power cut leaves it: the server's lock file is there, naming a process of the
# sandbox. Postgres takes a lock file whose process is gone; it is removed here so that a process
# of this machine with that number cannot be mistaken for it.
rm -f "$PGD/postmaster.pid"
mount --bind /dev "$R/dev" && mount -t proc proc "$R/proc" || fail "mounting /dev and /proc in the scratch root"
chroot --userspec=70:70 "$R" /usr/local/bin/postgres -D /var/lib/postgresql/data -c listen_addresses= -c unix_socket_directories=/tmp \
	-c shared_buffers=16MB -c max_connections=5 -c dynamic_shared_memory_type=mmap >"$WORK/scratch-pg.log" 2>&1 &
PGPID=$!
q() { chroot --userspec=70:70 "$R" /usr/local/bin/psql -h /tmp -U postgres -d app -Atc "$1" 2>&1; }
i=0
until got=$(q "select count(*) || ' ' || coalesce(min(n), 0) || ' ' || coalesce(max(n), 0) from acks") && case $got in *[!0-9\ ]* | "") false ;; *) true ;; esac; do
	kill -0 "$PGPID" 2>/dev/null || fail "the scratch Postgres exited: $(tail -5 "$WORK/scratch-pg.log")"
	i=$((i + 1)); [ $i -ge 120 ] && fail "the scratch Postgres does not answer: $got; $(tail -3 "$WORK/scratch-pg.log")"
	sleep 0.5
done
set -- $got
grep -q "redo starts at" "$WORK/scratch-pg.log" || fail "the scratch Postgres did not replay its log: $(grep -m3 -E 'LOG|FATAL' "$WORK/scratch-pg.log")"
REDO=$(grep -m1 -E "redo done at|redo starts at" "$WORK/scratch-pg.log" | sed 's/^.*LOG: *//')
REC=$(grep -m1 "automatic recovery in progress" "$WORK/scratch-pg.log" | sed 's/^.*LOG: *//')
kill -INT "$PGPID"; wait "$PGPID" 2>/dev/null; PGPID=""
umount "$R/proc" "$R/dev"
K=$3
[ "$1" = "$3" ] && [ "$2" = 1 ] || fail "the restored table has $1 rows from $2 to $3: a gap"
[ "$K" -ge "$K0" ] && [ "$K" -le "$K1" ] || fail "the restored table's last row $K is not between $K0, the last acknowledged before the run, and $K1, the first after it"
say "   restored ${ID1:0:8} with restic's check of every file; the scratch Postgres said \"$REC\" and \"$REDO\"; rows 1 to $K, no gap; $K0 <= $K <= $K1"
say "PASS L3.2 the backup restored into a scratch directory starts a scratch Postgres that replays its log and shows rows 1 to K with no gap, K between the last row acknowledged before the run and the first after it"

step "L3.3 the process running a backup is killed during it; the agent's restart cleans up"
# The target is stopped as soon as restic is working in the snapshot, so the run cannot end
# before the kill; it is let go after the agent's restart.
backup &
BPID=$!
i=0 RPID=""
until RPID=$(for p in $(pgrep -x restic); do case $(readlink "/proc/$p/cwd") in /run/nextgen/backup/*) echo "$p" ;; esac; done | head -1) && [ -n "$RPID" ]; do
	i=$((i + 1)); [ $i -ge 600 ] && fail "restic never worked in the snapshot within 30 s"
	kill -0 "$BPID" 2>/dev/null || fail "the run ended before restic worked in the snapshot"
	sleep 0.05
done
kill -STOP "$RSPID"
BP=$(pgrep -f "nextgen agent backup .*--dir $A" | head -1)
[ -n "$BP" ] || fail "no agent backup process to kill"
kill -9 "$BP"
wait "$BPID" 2>/dev/null
[ -n "$(snaps)" ] && [ -n "$(bmounts)" ] || fail "after the kill no snapshot is left to clean (snapshots: $(snaps); mounts: $(bmounts))"
# restic is the killed process's child with Pdeathsig SIGKILL (internal/restic): it goes with it.
i=0
while kill -0 "$RPID" 2>/dev/null; do i=$((i + 1)); [ $i -ge 50 ] && fail "restic $RPID still runs 5 s after the process that ran it was killed"; sleep 0.1; done
LEFT="snapshot $(snaps), mounted at $(bmounts), restic $RPID gone with the killed process"
n0=$(wc -l <"$A/log")
kill -9 "$NPID"; wait "$NPID" 2>/dev/null
startagent
i=0
until tail -n +$((n0 + 1)) "$A/log" | grep -q "removed the snapshot $VG/ngsnap-$VID, left by a cut run"; do
	i=$((i + 1)); [ $i -ge 100 ] && fail "the agent's restart did not remove the snapshot: $(tail -n +$((n0 + 1)) "$A/log" | head -5)"
	sleep 0.1
done
LOGL=$(tail -n +$((n0 + 1)) "$A/log" | grep -m1 "failed: the run was cut")
[ -n "$LOGL" ] || fail "the agent's log does not say the run failed: $(tail -n +$((n0 + 1)) "$A/log" | head -5)"
[ -z "$(snaps)" ] && [ -z "$(bmounts)" ] || fail "after the agent's restart: snapshots $(snaps), mounts $(bmounts)"
kill -0 "$RPID" 2>/dev/null && fail "the orphaned restic $RPID still runs after the agent's restart"
REC=$(grep -l '"state": "failed"' "$A"/backup-runs-by-hand/*.json | xargs grep -l "the run was cut" | head -1)
[ -n "$REC" ] || fail "no record of the cut run marked failed in $A/backup-runs-by-hand"
kill -CONT "$RSPID"
waitv 60 pg ready ready
backup
[ "$CODE" = 0 ] || fail "the run after the restart exited $CODE: $OUT"
ID3=$(bid)
try list
N3=$(say "$OUT" | sed -n 's/^\([0-9]*\) backups$/\1/p')
say "   left by the kill: $LEFT; at the agent's restart: \"$(say "$LOGL" | cut -c1-160)\", the snapshot removed; the record $(basename "$REC") says failed; the next run: backup ${ID3:0:8}, the target lists $N3"
say "PASS L3.3 the agent is killed during a run: at its restart the snapshot is removed, the run is reported failed, and the next run is good"

step "L3.4 a volume group with no room"
lvcreate -qq -y -l 100%FREE -n ngfill-backupnode "$VG" >/dev/null 2>&1 || fail "filling $VG"
FREE=$(vgs --noheadings --units b --nosuffix -o vg_free "$VG" | tr -d ' ')
V0=$(lvs --noheadings --units b --nosuffix -o lv_size,lv_tags "$VG/ngv-$VID" | tr -s ' ')
M0=$(findmnt -rn -o TARGET -S "/dev/$VG/ngv-$VID")
KA=$(acked)
backup
[ "$CODE" = 1 ] || fail "agent backup with no room exited $CODE: $OUT"
NEED=$(python3 -I -c "import sys; s=int(sys.argv[1]); n=max(s//10, 64<<20); print((n + (4<<20) - 1)//(4<<20)*(4<<20))" "$(lvs --noheadings --units b --nosuffix -o lv_size "$VG/ngv-$VID" | tr -d ' ')")
need "has $FREE bytes free" "the line with no room"
need "needs $NEED" "the line with no room"
[ "$(say "$OUT" | wc -l)" = 1 ] || fail "more than one line: $OUT"
lvremove -qq -y "$VG/ngfill-backupnode" >/dev/null 2>&1 || fail "removing the filler"
[ -z "$(snaps)" ] || fail "a snapshot was made with no room: $(snaps)"
[ "$(lvs --noheadings --units b --nosuffix -o lv_size,lv_tags "$VG/ngv-$VID" | tr -s ' ')" = "$V0" ] || fail "the volume's logical volume changed"
[ "$(findmnt -rn -o TARGET -S "/dev/$VG/ngv-$VID")" = "$M0" ] || fail "the volume's mount changed"
sleep 1
[ "$(acked)" -gt "$KA" ] || fail "the writer stopped"
say "   $(say "$OUT" | cut -c1-260)"
say "   the volume's size, label and mount are as they were; no snapshot; the writer went on"
say "PASS L3.4 a volume group with no room: the run fails with the two figures and the volume is untouched"

step "L3.5 a wrong credential"
n0=$(wc -l <"$A/log")
CRED0=$CRED
CRED=$WORK/cred-wrong
backup
CRED=$CRED0
[ "$CODE" = 1 ] || fail "agent backup with a wrong credential exited $CODE: $OUT"
[ "$(say "$OUT" | wc -l)" = 1 ] || fail "more than one line: $OUT"
need "refused the credential (HTTP 401)" "the line of a wrong credential"
RK=$(python3 -I - "$KEY" root/$T pg-data <<'PY'
import hashlib, hmac, struct, sys
def hkdf(ikm, info, n=32):
    prk = hmac.new(b"\0" * 32, ikm, hashlib.sha256).digest()
    out, t, i = b"", b"", 1
    while len(out) < n:
        t = hmac.new(prk, t + info + bytes([i]), hashlib.sha256).digest()
        out, i = out + t, i + 1
    return out[:n]
root = bytes.fromhex(open(sys.argv[1]).read().strip())
base = hkdf(root, b"nextgen backup repositories v1")
p, n = sys.argv[2].encode(), sys.argv[3].encode()
k = hkdf(base, b"volume\0" + struct.pack(">H", len(p)) + p + struct.pack(">H", len(n)) + n)
print(k.hex(), hashlib.sha256(b"nextgen backup repository key id\0" + k).hexdigest()[:16])
PY
)
RKID=${RK#* } RK=${RK% *}
"$BIN" backup key check --secret-key "$KEY" --tenant root/$T --volume pg-data | grep -q "repository key $RKID " || fail "this script's derivation of the repository key differs from nextgen's"
ROOTHEX=$(tr -d ' \n' <"$KEY")
secrets="$RPASS wrong-$RPASS $RK $ROOTHEX"
names="PG_VERSION postgresql.conf pg_hba.conf pg_wal pg_xact base/"
LINE=$OUT
for s in $secrets $names; do
	case $LINE in *"$s"*) fail "the line holds a secret or a file's name ($(say "$s" | cut -c1-4)...): $LINE" ;; esac
done
for s in $secrets $names; do
	grep -qF -- "$s" "$A/log" && fail "the agent's log holds a secret or a file's name ($(say "$s" | cut -c1-4)...)"
done
# Every file on the machine's disks but the three the script gave (the credentials and the root
# key's file) and the scratch restore of the volume.
hits=$(for s in $secrets; do
	grep -rlF --exclude-dir=proc --exclude-dir=sys --exclude-dir=dev -- "$s" / 2>/dev/null
done | sort -u | grep -vxF -e "$WORK/cred" -e "$WORK/cred-wrong" -e "$KEY" | grep -v "^$WORK/scratch/")
[ -z "$hits" ] || fail "files on disk hold the credential or a key: $hits"
say "   \"$(say "$LINE" | cut -c1-200)\"; the credential, the wrong one, the root key and the volume's repository key (identifier $RKID) are in no line of the agent's log ($(($(wc -l <"$A/log") - n0)) new) and in no file on the machine but the script's own inputs, searched from /"
say "PASS L3.5 a wrong credential: the run fails with one line, and neither the credential, the key nor a file's name is in the line, the agent's log or a file on disk"

if [ "${BACKUP_MEASURE_MIB:-0}" -gt 0 ]; then
	step "measured once: a volume with ${BACKUP_MEASURE_MIB} MiB of random data"
	MID=$(cat /proc/sys/kernel/random/uuid)
	lvcreate -qq -y --type linear -L "$((BACKUP_MEASURE_MIB + BACKUP_MEASURE_MIB / 8 + 64))M" -n "ngv-$MID" "$VG" >/dev/null || fail "making the measured volume"
	mkfs.ext4 -q -m 0 "/dev/$VG/ngv-$MID" && lvchange -qq --addtag nextgen.name=$T/measure "$VG/ngv-$MID" || fail "formatting the measured volume"
	mkdir -p "$WORK/measure" && mount -o "rw,nodev,nosuid,noatime" "/dev/$VG/ngv-$MID" "$WORK/measure" && mkdir "$WORK/measure/data" || fail "mounting it"
	for i in $(seq 1 $((BACKUP_MEASURE_MIB / 64))); do head -c $((64 << 20)) /dev/urandom >"$WORK/measure/data/f$i"; done
	sync
	mrepo=http://127.0.0.1:$RPORT/$RUSER/root-$T-measure
	m() { local t0 t1; t0=$(now_ms); OUT=$("$BIN" agent backup --volume-group "$VG" --volume $T/measure --repo "$mrepo" --credential "$CRED" --secret-key "$KEY" --store "$STORE" --dir "$A" 2>&1) || fail "the measured backup: $OUT"; t1=$(now_ms); MS=$((t1 - t0)); }
	m
	say "   first backup: $(badded) bytes added in $MS ms ($(du -sb "$WORK/measure/data" | cut -f1) bytes in the volume)"
	dd if=/dev/urandom of="$WORK/measure/data/f1" bs=1M count=1 seek=7 conv=notrunc status=none && sync
	m
	say "   second backup, one MiB of one file changed: $(badded) bytes added in $MS ms"
	umount "$WORK/measure" && lvremove -qq -y "$VG/ngv-$MID" >/dev/null
fi

step "L3.7 through the control plane"
say "NOT RUN L3.7: it waits for L1 (the schedule) to order a run; the agent's half of an order is built and not shown here"

STEP=end
PASSED=1
say ""
say "backup-node.sh: L3.1 to L3.6 passed; L3.7 not run"
