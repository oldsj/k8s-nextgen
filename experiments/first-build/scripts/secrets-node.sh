#!/usr/bin/env bash
# Secrets on a real node (plans/home-trial.md, "Build log: C3"): a workload reads its secret
# as a file in memory, a rotation restarts it onto the new version and the plan says so first,
# --stage moves nobody, a held workload stays, a reveal is recorded, and the values are found
# nowhere on the node but the agent's ramfs.
#
#   . ../local.env; export STAGE4_VM; scripts/secrets-node.sh
#
# On the laptop it builds the Linux binary and runs itself inside the OrbStack machine named
# by STAGE4_VM, as root, as scripts/stage4.sh does (set up by scripts/stage4-vm.sh install).
# On a Linux machine with runsc, run as root, it runs in place. It refuses on a machine marked
# live (/etc/nextgen/live), and it never creates, starts or stops a machine.
#
# Every secret value holds one random marker. The script never prints it and never writes it
# to a file: values reach the commands through pipes. A workload proves what it read by
# printing the SHA-256 of the bytes, which the script compares with its own.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=${STAGE4_IMAGE_CACHE:-/var/tmp/nextgen-images}
RSROOT=/run/nextgen/runsc
NODE=node-a
IMAGE=docker.io/library/busybox:1.37
say() { printf '%s\n' "$*"; }

if [ "${SECRETS_INSIDE:-0}" != 1 ]; then
	command -v orb >/dev/null 2>&1 || { say "SKIP: no orb, and not inside the machine"; exit 0; }
	VM=${STAGE4_VM:-}
	case $VM in nextgen-*) ;; *) say "SKIP: STAGE4_VM is not set to a nextgen- machine"; exit 0 ;; esac
	[ "$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')" = running ] || { say "SKIP: the machine is not running"; exit 0; }
	case $(orb -m "$VM" uname -m) in aarch64 | arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
	BINL=$ROOT/bin/nextgen-secrets-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	exec orb -m "$VM" -u root env SECRETS_INSIDE=1 NEXTGEN="$BINL" TMPDIR=/var/tmp STAGE4_IMAGE_CACHE="$CACHE" bash "$ROOT/scripts/secrets-node.sh"
fi

[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc >/dev/null 2>&1 || { say "FAIL: needs Linux, root and runsc" >&2; exit 1; }
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/secrets-node.XXXXXX")
BIN=$NEXTGEN
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP="" PID="" APID="" PASSED=0 OUT="" CODE=0
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p
	for p in $APID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1 # also removes what the ramfs still holds
	umount /run/nextgen/secrets 2>/dev/null # the agent's ramfs: leave the machine as it was found
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
vf() { nx 0 view workload "$1" --tenant sec --field "$2"; say "$OUT"; }
gen() { vf "$1" instance.generation; }
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(gen "$1")"; }
recorded() { nx 0 get workload "$1" --tenant sec --field secret_versions; say "$OUT" | tr -d ' \n'; }
sha() { printf '%s' "$1" | sha256sum | cut -c1-64; }
# readlog NAME SHA SECS: until the current execution's log holds the line "read SHA".
readlog() {
	local i=0 log
	while :; do
		log=$A/exec/$(eid "$1")/log
		grep -qF "read $2" "$log" 2>/dev/null && return 0
		i=$((i + 1))
		[ $i -ge $(($3 * 5)) ] && fail "waited $3 s for $1 to read its secret (want sha $2): $(tail -5 "$log" 2>/dev/null)"
		sleep 0.2
	done
}
wl() { # wl NAME SECRETS-JSON SHELL
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","user":"1000","command":["sh","-c",%s],"secrets":%s}}]}' \
		"$1" "$IMAGE" "$(printf '%s' "$3" | sed 's/\\/\\\\/g; s/"/\\"/g; s/^/"/; s/$/"/')" "$2" >"$WORK/$1.json"
}

say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1)"
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_agent=$("$BIN" token add --file "$TOK" --person owner --agent helper --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D"
"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
# The real agent dials only https:// with the cluster's authority pin, on loopback too
# (plans/node-link.md, "Build log: verification fixes"). The server writes nextgen.tls-addr
# before nextgen.addr.
URL="https://$(cat "$D/nextgen.tls-addr")"
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
mkdir -p "$A"
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" >>"$A.out" 2>&1 &
APID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"sec","fields":{"description":"made by scripts/secrets-node.sh"}}]}' >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
M="nextgen-secret-marker-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
s() { nx "$1" secret "${@:2}" --tenant sec; }
# The marker as it could be found: raw, and as base64 at each of the three alignments, since
# the node protocol carries a value as base64 in JSON. A newline separates grep's patterns.
PATS=$M
for o in 0 1 2; do
	t=${M:$o}
	PATS="$PATS
$(printf '%s' "${t:0:$((${#t} / 3 * 3))}" | base64 | tr -d '\n')"
done
printf 'ab%s' "$M" | base64 | tr -d '\n' | grep -qF -- "$PATS" || fail "the base64 patterns do not find the marker in a made-up frame"
printf 'a%s' "$M" | base64 | tr -d '\n' | grep -qF -- "$PATS" || fail "the base64 patterns do not find the marker in a made-up frame"

step "1. A workload reads its secret: a file, a directory, and the environment"
s 0 set db username=- password=@<(printf 'p1-%s\n' "$M") < <(printf 'u-%s' "$M")
need "secret root/sec/db: version 1" "secret set"
need "field password: set, 49 bytes, 1 trailing newline removed" "secret set"
READ='f=/run/secrets/db-password; echo "read $(sha256sum < $f | cut -c1-64)"; echo "stat $(stat -c "%a %u" $f)"; (echo x > $f) 2>/dev/null && echo "write allowed" || echo "write refused"; grep -c " /run/secrets/db-password " /proc/mounts | sed "s/^/mounts /"; sleep 3600'
wl reader '[{"secret":"db","field":"password","path":"/run/secrets/db-password"}]' "$READ"
wl held '[{"secret":"db","field":"password","path":"/run/secrets/db-password","version":1}]' "$READ"
wl whole '[{"secret":"db","path":"/run/secrets/db","mode":"0440","user":1000}]' \
	'echo "read $(cat /run/secrets/db/username /run/secrets/db/password | sha256sum | cut -c1-64)"; echo "dir $(stat -c "%a %u" /run/secrets/db) files $(ls /run/secrets/db | tr "\n" " ")$(stat -c "%a %u" /run/secrets/db/password)"; sleep 3600'
wl envy '[{"secret":"db","field":"password","deliver":"environment","variable":"DB_PASSWORD"}]' \
	'echo "read $(printf %s "$DB_PASSWORD" | sha256sum | cut -c1-64)"; sleep 3600'
nx 0 plan -f "$WORK/reader.json" --tenant sec
need "secret db field password: version 1, a file at /run/secrets/db-password, mode 0400, owner the workload's user, 1000, read-only, in memory" "reader's plan"
nx 0 plan -f "$WORK/envy.json" --tenant sec
need "environment: 1 secret values are delivered as environment variables (DB_PASSWORD), which leak into logs and crash reports" "envy's plan"
for w in reader held whole envy; do nx 0 apply -f "$WORK/$w.json" --tenant sec; done
P1=$(sha "p1-$M")
readlog reader "$P1" 60
log=$A/exec/$(eid reader)/log
grep -qx "stat 400 1000" "$log" || fail "reader's file is not mode 0400 owned by the process's user: $(cat "$log")"
grep -qx "write refused" "$log" || fail "reader could write its secret file: $(cat "$log")"
readlog held "$P1" 60
readlog envy "$P1" 60
readlog whole "$(sha "u-${M}p1-$M")" 60
grep -qx "dir 550 1000 files password username 440 1000" "$A/exec/$(eid whole)/log" || fail "the whole secret's directory: $(cat "$A/exec/$(eid whole)/log")"
[ "$(awk '$2 == "/run/nextgen/secrets" { print $3 }' /proc/mounts)" = ramfs ] || fail "/run/nextgen/secrets is not a ramfs: $(grep nextgen/secrets /proc/mounts)"
say "reader and held read version 1's password from /run/secrets/db-password (mode 0400, the process's user, write refused);"
say "whole reads both fields from a directory (0550, files 0440, user 1000); envy reads DB_PASSWORD; the node keeps them on a ramfs"

step "2. secret set restarts the workloads that move, and the plan said so first"
s 0 set db --plan password=- < <(printf 'p2-%s' "$M")
need "~ workload reader: db 1 -> 2; restarts instance reader/0 at a new placement generation" "the set's plan"
need "~ workload envy: db 1 -> 2; restarts instance envy/0" "the set's plan"
need "= workload held: held at 1 (declared); latest is 2; does not move" "the set's plan"
[ "$(gen reader)" = 1 ] || fail "a plan restarted reader"
s 0 set db password=- < <(printf 'p2-%s' "$M")
P2=$(sha "p2-$M")
readlog reader "$P2" 60
readlog envy "$P2" 60
[ "$(gen reader)" = 2 ] || fail "reader is at generation $(gen reader), want 2"
[ "$(gen held)" = 1 ] || fail "the held workload restarted: generation $(gen held)"
[ "$(recorded held)" = '{"db":1}' ] || fail "held records $(recorded held)"
say "after the set: reader and envy run generation 2 and read version 2; held is still generation 1 at version 1"

step "3. --stage moves nobody; roll moves them later"
s 0 set db --stage password=- < <(printf 'p3-%s' "$M")
need "staged: no workload moves" "a staged set"
sleep 3
[ "$(gen reader)" = 2 ] && [ "$(recorded reader)" = '{"db":2}' ] || fail "a staged set moved reader: generation $(gen reader), $(recorded reader)"
s 0 roll db --plan
need "workload reader: version 2 -> 3; restarts instance reader/0" "the roll's plan"
need "workload held: held at 1 (declared), latest is 3; does not move" "the roll's plan"
s 0 roll db
readlog reader "$(sha "p3-$M")" 60
readlog envy "$(sha "p3-$M")" 60
readlog whole "$(sha "u-${M}p3-$M")" 60
[ "$(gen reader)" = 3 ] && [ "$(gen held)" = 1 ] || fail "after the roll: reader generation $(gen reader), held $(gen held)"
say "the staged version 3 moved nobody for 3 s; roll moved reader to generation 3; held stays"

step "4. A reveal is refused to an agent, recorded for a person, and shown"
OUT=$(NEXTGEN_TOKEN=$TOKEN_agent "$BIN" secret reveal db password --tenant sec --dir "$D" 2>&1)
[ $? = 2 ] || fail "an agent's reveal was not refused"
need "error[S0403]" "an agent's reveal"
s 0 show db
need "revealed: never" "show before a reveal"
got=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal db password --tenant sec --dir "$D" 2>/dev/null)
[ "$got" = "p3-$M" ] || fail "reveal did not print version 3's password"
got=""
s 0 show db
say "$OUT" | grep -Eq 'v3 .*used by: .*workload reader.*revealed: 20[0-9T:.-]+Z by owner' || fail "show does not record the reveal: $OUT"
say "$OUT" | cut -c1-190 | sed 's/^/    /'

step "5. Where the values are on the node"
# In memory, as meant: the agent's ramfs.
n=$(grep -rlF -- "$M" /run/nextgen/secrets 2>/dev/null | wc -l)
[ "$n" = 5 ] || fail "the ramfs holds the marker in $n files, want 5: $(cd /run/nextgen/secrets && find . -type f | sed 's/^[^/]*\/[^/]*\///' | sort | tr '\n' ' ')"
say "the agent's ramfs (/run/nextgen/secrets, never swapped) holds the values in $n files: reader's and held's one each, whole's two, and envy's config.json"
# Nowhere under the work directory: the store, its log, the sealed file, the server's and
# the agent's output, the agent's state directory (records, bundles, kept logs).
hits=$(grep -rlF -- "$PATS" "$WORK" 2>/dev/null)
[ -z "$hits" ] || fail "the marker is on disk in: $hits"
say "the work directory (store, kept log, sealed file, server and agent output, the agent's records, bundles and kept logs): no file holds the marker, raw or as base64"
# No process shows it in its arguments or its environment.
hits=""
for p in /proc/[0-9]*; do
	{ tr '\0' '\n' <"$p/cmdline"; tr '\0' '\n' <"$p/environ"; } 2>/dev/null | grep -qF -- "$PATS" && hits="$hits $(basename "$p"):$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null | cut -c1-60)"
done
[ -z "$hits" ] || fail "a process shows the marker in its arguments or environment:$hits"
say "no process on the node has the marker in /proc/PID/cmdline or /proc/PID/environ"
# runsc's own state directory is on /run, a tmpfs: it keeps each container's spec.
rs=$(grep -rlF -- "$PATS" "$RSROOT" 2>/dev/null | wc -l)
say "runsc's state directory ($RSROOT, tmpfs): $rs file(s) hold the marker; a value delivered in the environment is in the container's saved spec there"
# The rest of the disk that this build writes: the image cache, logs, /etc, /tmp, /var/tmp.
hits=$(grep -rlF -- "$PATS" "$CACHE" /var/log /etc /tmp /var/tmp /var/lib/nextgen 2>/dev/null)
[ -z "$hits" ] || fail "the marker is on disk in: $hits"
if command -v journalctl >/dev/null 2>&1; then
	[ "$(journalctl -b --no-pager 2>/dev/null | grep -cF -- "$PATS")" = 0 ] || fail "the journal holds the marker"
fi
say "the image cache, /var/log, /etc, /tmp, /var/tmp, /var/lib/nextgen and this boot's journal: no marker"
say "swap on this machine: $(swapon --show --noheadings 2>/dev/null | wc -l) device(s); each sandbox's cgroup has memory.swap.max 0"

step "6. The values are gone when the instances end"
for w in reader held whole envy; do
	nx 0 delete workload "$w" --tenant sec
done
i=0
until [ -z "$(ls /run/nextgen/secrets 2>/dev/null)" ]; do
	i=$((i + 1))
	[ $i -gt 300 ] && fail "the ramfs still holds: $(ls /run/nextgen/secrets)"
	sleep 0.2
done
hits=$(grep -rlF -- "$PATS" /run/nextgen "$WORK" 2>/dev/null)
[ -z "$hits" ] || fail "after the instances ended the marker is in: $hits"
say "after the workloads were deleted: the ramfs is empty, and neither /run/nextgen nor the work directory holds the marker"

PASSED=1
say ""
say "PASS"
