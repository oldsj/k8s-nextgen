#!/usr/bin/env bash
# Postgres, its dumps and the restore drill on a real node (plans/home-trial.md, C6 and
# "Build log: C6"). It brings up examples/postgres: Postgres on a Pinned volume with a
# generated password nobody sees, and the dump workload on a second Pinned volume. Then:
#
#   1. a client writes rows, each acknowledged only after Postgres commits it;
#   2. the gate: Postgres's sandbox is killed with SIGKILL mid-write, and every acknowledged
#      row is there after the restart;
#   3. a stop by the agent gives Postgres a clean shutdown: the next start needs no recovery;
#   4. a dump and a restore test, with the restore test's memory peak under 80% of its limit;
#   5. the data volume is lost: the agent and every sandbox are killed, the volume's logical
#      volume is removed, and the agent comes back. It reports the volume missing (R0112) and
#      does not make it again, since the control plane says it existed; `volume replace
#      pg-data --empty` acknowledges the loss, and Postgres starts empty;
#   6. the newest dump is restored, and the rows are all there.
#
#   . ../local.env; export STAGE4_VM; scripts/home3-postgres.sh
#   BUILD_SSH=<ssh alias> scripts/home3-postgres.sh     # a machine reached by ssh, with sudo
#
# On the laptop it builds the Linux binary and runs itself inside the OrbStack machine named
# by STAGE4_VM, as root, as scripts/secrets-node.sh does. On a Linux machine with runsc, run
# as root, it runs in place. It refuses on a machine marked live (/etc/nextgen/live), and it
# never creates, starts or stops a machine. Volumes come from the volume group HOME3_VG: by
# default the test bed's (scripts/home-trial/testbed.sh), and over ssh the machine's own
# group "nextgen". If the group is there it is used and left up, else the script brings the
# test bed up and takes it down again. The script removes only the logical
# volumes it made.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=${STAGE4_IMAGE_CACHE:-/var/tmp/nextgen-images}
RSROOT=/run/nextgen/runsc
NODE=node-a
T=pg
say() { printf '%s\n' "$*"; }

if [ "${PG_INSIDE:-0}" != 1 ] && [ -n "${BUILD_SSH:-}" ]; then
	# A machine reached by ssh (BUILD_SSH, an alias from ~/.ssh/config): the binary, this
	# script, the test bed script and the examples are copied to /var/tmp/home3-src there, and
	# the script runs as root through sudo.
	case $(ssh "$BUILD_SSH" uname -m) in aarch64 | arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
	BINL=$ROOT/bin/nextgen-pg-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	(cd "$ROOT" && COPYFILE_DISABLE=1 tar --no-xattrs -czf - scripts/home3-postgres.sh scripts/home-trial/testbed.sh examples/postgres -C bin "$(basename "$BINL")") |
		ssh "$BUILD_SSH" 'rm -rf /var/tmp/home3-src && mkdir -p /var/tmp/home3-src/bin && tar -xzf - -C /var/tmp/home3-src && mv /var/tmp/home3-src/nextgen-pg-linux-* /var/tmp/home3-src/bin/nextgen' ||
		{ say "FAIL: copy to the machine" >&2; exit 1; }
	exec ssh "$BUILD_SSH" sudo env PG_INSIDE=1 HOME3_VG="${HOME3_VG:-nextgen}" NEXTGEN=/var/tmp/home3-src/bin/nextgen TMPDIR=/var/tmp STAGE4_IMAGE_CACHE="$CACHE" bash /var/tmp/home3-src/scripts/home3-postgres.sh
fi
if [ "${PG_INSIDE:-0}" != 1 ]; then
	command -v orb >/dev/null 2>&1 || { say "SKIP: no orb, and not inside the machine"; exit 0; }
	VM=${STAGE4_VM:-}
	case $VM in nextgen-*) ;; *) say "SKIP: STAGE4_VM is not set to a nextgen- machine"; exit 0 ;; esac
	[ "$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')" = running ] || { say "SKIP: the machine is not running"; exit 0; }
	case $(orb -m "$VM" uname -m) in aarch64 | arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
	BINL=$ROOT/bin/nextgen-pg-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	exec orb -m "$VM" -u root env PG_INSIDE=1 NEXTGEN="$BINL" TMPDIR=/var/tmp STAGE4_IMAGE_CACHE="$CACHE" bash "$ROOT/scripts/home3-postgres.sh"
fi

[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc >/dev/null 2>&1 || { say "FAIL: needs Linux, root and runsc" >&2; exit 1; }
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/home3-postgres.XXXXXX")
BIN=$NEXTGEN
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP="" PID="" APID="" PASSED=0 OUT="" CODE=0 TBUP=0 VG=${HOME3_VG:-ngtestbed} LVS0=""
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
# The logical volumes in the group that this run did not find there.
ours() { lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ' | grep -vxF -e "${LVS0:-none}" | grep '^ngv-'; }
cleanup() {
	local p m lv
	for p in $APID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	for m in "$A"/volumes/*; do [ -d "$m" ] && umount "$m" 2>/dev/null; done
	for lv in $(ours); do lvremove -qq -y "$VG/$lv" >/dev/null 2>&1 || say "could not remove $VG/$lv"; done
	[ "$TBUP" = 1 ] && bash "$ROOT/scripts/home-trial/testbed.sh" down >/dev/null 2>&1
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
vf() { nx 0 view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
log() { cat "$A/exec/$(eid "$1")/log" 2>/dev/null; }
rs() { runsc --root "$RSROOT" "$@"; }
# ready NAME SECS [GEN]: until NAME is ready, at generation GEN or later when given.
ready() {
	local i=0
	until [ "$(vf "$1" ready)" = ready ] && [ "$(vf "$1" instance.generation)" -ge "${3:-0}" ]; do
		i=$((i + 1))
		[ $i -ge "$2" ] && fail "waited $2 s for $1 to be ready: $(nx any view workload "$1" --tenant $T; say "$OUT" | tail -8)"
		sleep 1
	done
}
# sql SQL: run in pg's sandbox over its local socket (the image trusts local connections).
sql() { rs exec "$(eid pg)" psql -U postgres -d app -Atc "$1" 2>&1; }
# acked: the writer's last acknowledged row. Once the writer is deleted, WID names its execution.
acked() { if [ -n "${WID:-}" ]; then cat "$A/exec/$WID/log"; else log pg-writer; fi | sed -n 's/^ack //p' | tail -1; }
volid() { sed -n "s/.*volume \([^ ]*\/\)\{0,1\}$1 (\([^)]*\)): mounted.*/\2/p" "$A.out" | tail -1; }

say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1); memory: $(free -m | awk '/^Mem:/ { print $2 " MiB, " $7 " MiB available" }')"
if ! vgs "$VG" >/dev/null 2>&1; then
	TBUP=1
	bash "$ROOT/scripts/home-trial/testbed.sh" up >"$WORK/tb.env" 2>"$WORK/tb.err" || fail "testbed.sh up: $(tail -3 "$WORK/tb.err")"
fi
LVS0=$(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ')
say "volume group $VG: $(vgs --noheadings --units m -o vg_size,vg_free "$VG" | awk '{ print $1 " in all, " $2 " free" }')"
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"
"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 120s >>"$D.out" 2>>"$D.err" &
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
agent() {
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" --volume-group "$VG" >>"$A.out" 2>&1 &
	APID=$!
}
agent
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/home3-postgres.sh"}}]}' $T >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
EX=$ROOT/examples/postgres

step "0. Bring up Postgres and the dump workload"
nx 0 secret generate pg password --tenant $T
say "$OUT"
nx 0 plan -f "$EX/postgres.json" --tenant $T
say "$OUT" | grep -iE 'secret|volume|memory|stop' | sed 's/^/  plan: /'
need "secret pg field password: version 1, a file at /run/secrets/pg-password, mode 0400" "the plan"
nx 0 apply -f "$EX/postgres.json" --tenant $T
t0=$(date +%s)
ready pg 300
say "pg ready $(($(date +%s) - t0)) s after apply (with the image pull, if any), generation $(vf pg instance.generation), image $(vf pg image_digest)"
ready pg-backup 120
say "pg-backup ready; its report: $(cat "$A/volumes/$(volid pg-dumps)/data/report" 2>/dev/null | tail -1)"
log pg | grep -E 'initdb|PostgreSQL init process complete|ready to accept' | sed 's/^/  pg: /'
PGDATA_ID=$(volid pg-data)
[ -n "$PGDATA_ID" ] || fail "the agent's log names no volume pg-data"
say "pg-data is volume $PGDATA_ID; host view of its data directory: $(ls "$A/volumes/$PGDATA_ID/data" | head -5 | tr '\n' ' ')"
# Postgres runs as the image's postgres user by number (the workload's user), never as root;
# the volume's root was made owned by it.
own=$(stat -c %u:%g "$A/volumes/$PGDATA_ID/data")
[ "$own" = 70:70 ] || fail "pg-data's root is owned by $own, not the workload's user 70:70"
pid=$(rs exec "$(eid pg)" sh -c 'head -1 "$PGDATA/postmaster.pid"' 2>/dev/null)
say "pg-data's root owned by $own; postgres runs as uid $(rs exec "$(eid pg)" sh -c "awk '/^Uid/ {print \$2}' /proc/$pid/status")"

[ -e "$A/volumes/$PGDATA_ID/data/PG_VERSION" ] || fail "no PG_VERSION at the top of pg-data: is PGDATA on the volume?"

step "1. A client writes rows, each acknowledged after its commit"
nx 0 apply -f "$EX/writer.json" --tenant $T
ready pg-writer 60
i=0
until [ "$(acked)" -ge 200 ] 2>/dev/null; do
	i=$((i + 1))
	[ $i -ge 60 ] && fail "the writer acknowledged $(acked) rows in 60 s: $(log pg-writer | tail -3)"
	sleep 1
done
say "acknowledged so far: $(acked)"

step "2. The gate: Postgres killed with SIGKILL mid-write keeps every acknowledged row"
g=$(vf pg instance.generation)
before=$(acked)
rs kill "$(eid pg)" KILL || fail "runsc kill"
say "killed pg generation $g with SIGKILL at ack $before"
ready pg 120 $((g + 1))
log pg | grep -E 'not properly shut down|automatic recovery|redo done|ready to accept' | sed 's/^/  pg: /'
i=0
until [ "$(acked)" -ge $((before + 100)) ] 2>/dev/null; do
	i=$((i + 1))
	[ $i -ge 60 ] && fail "the writer did not go on after the restart: $(log pg-writer | tail -3)"
	sleep 1
done
WID=$(eid pg-writer)
nx 0 delete workload pg-writer --tenant $T
sleep 3
M=$(acked)
got=$(sql "select count(*) from acks where n <= $M")
extra=$(sql "select count(*) from acks where n > $M")
say "last acknowledged: $M; rows 1 to $M present: $got; rows past it (committed, ack not printed): $extra"
[ "$got" = "$M" ] || fail "acknowledged rows lost: $got of $M"
cat "$A/exec/$WID/log" | grep -c '^fail ' | sed 's/^/  inserts that failed while pg was down: /'

step "3. A stop by the agent gives Postgres a clean shutdown"
g=$(vf pg instance.generation)
old=$(eid pg)
sed 's/"POSTGRES_DB": "app"}/"POSTGRES_DB": "app", "DRILL": "restart"}/' "$EX/postgres.json" >"$WORK/pg2.json"
nx 0 apply -f "$WORK/pg2.json" --tenant $T
ready pg 120 $((g + 1))
grep -E 'SIGTERM|shutting down|shut down|exited' "$A/exec/$old/log" | sed 's/^/  old pg: /'
log pg | grep -E 'was shut down at|not properly|automatic recovery' | sed 's/^/  new pg: /'
log pg | grep -q 'not properly shut down' && fail "the restart after a stop needed recovery"
log pg | grep -q 'was shut down at' || fail "the new generation's log does not say the last shutdown was clean"

step "4. A dump and a restore test"
R=$(sql "select count(*) from acks")
say "rows before the dump: $R"
DUMPS=$A/volumes/$(volid pg-dumps)/data
touch "$DUMPS/now"
i=0
until grep -q 'restore test ok\|FAILED' "$DUMPS/report" 2>/dev/null; do
	i=$((i + 1))
	[ $i -ge 180 ] && fail "no restore test report in 180 s: $(tail -3 "$DUMPS/report" 2>/dev/null) $(log pg-backup | tail -3)"
	sleep 1
done
sed 's/^/  report: /' "$DUMPS/report"
grep -q FAILED "$DUMPS/report" && fail "the dump workload reported a failure"
ls -l "$DUMPS" | sed 's/^/  dumps: /'
peak=$(vf pg-backup memory_peak)
lim=$((512 << 20))
say "pg-backup memory peak: $((peak >> 20)) MiB of $((lim >> 20)) MiB ($((peak * 100 / lim))%); pg: $(($(vf pg memory_peak) >> 20)) MiB of 512 MiB"
[ "$peak" -lt $((lim * 8 / 10)) ] || fail "the restore test's memory peak is over 80% of its limit"

step "5. pg-data's logical volume is lost: the node reports it missing, and does not make it again"
# The agent and its sandboxes are killed, the volume is unmounted and its logical volume
# removed, and the agent comes back. The control plane recorded pg-data's contents as existing
# when the node first reported it made, and says so in every Assign (Volume.existing): the
# node reports it missing (R0112) and does not make an empty one under the same identity. The
# loss is acknowledged with volume replace --empty; then the node makes it empty, and
# Postgres starts on an empty cluster.
kill -9 "$APID"
wait "$APID" 2>/dev/null
"$BIN" agent clean 2>&1 | tail -1 | sed 's/^/  agent clean: /'
for m in "$A"/volumes/*; do umount "$m" 2>/dev/null; done
lvremove -qq -y "$VG/ngv-$PGDATA_ID" || fail "lvremove"
say "removed $VG/ngv-$PGDATA_ID"
g=$(vf pg instance.generation)
agent
i=0
while :; do
	nx 0 view workload pg --tenant $T
	has R0112 && break
	lvs "$VG/ngv-$PGDATA_ID" >/dev/null 2>&1 && fail "the node made pg-data again, empty, under the same identity: the node's half of Volume.existing is not in ($(lvs --noheadings -o lv_name,lv_time "$VG/ngv-$PGDATA_ID" 2>/dev/null))"
	i=$((i + 1))
	[ $i -ge 90 ] && fail "no R0112 within 90 s: $OUT"
	sleep 1
done
say "$OUT" | grep -E 'R0112|the node said' | sed 's/^ */  /'
nx 2 volume replace pg-data --tenant $T
need "volume replace needs --empty" "replace without --empty"
nx 0 volume replace pg-data --empty --tenant $T --plan
say "$OUT" | grep -E 'replacements|gone|starts empty' | sed 's/^/  plan: /'
nx 0 volume replace pg-data --empty --tenant $T
say "  $(say "$OUT" | tail -1)"
ready pg 240 $((g + 1))
log pg | grep -E 'initdb|init process complete' | head -2 | sed 's/^/  pg: /'
say "after the replace, an empty database: $(sql "select count(*) from pg_tables where tablename = 'acks'") table acks"
sql "select count(*) from acks" | grep -qx "$R" && fail "the table survived the lost volume: the drill lost nothing"

step "6. The newest dump is restored"
ready pg-backup 120
newest=$(ls -1 "$DUMPS"/app-*.dump | sort | tail -1)
say "restoring $(basename "$newest")"
rs exec "$(eid pg-backup)" sh -c 'PGPASSWORD=$(cat /run/secrets/pg-password) pg_restore -h pg -U postgres -d app --clean --if-exists --no-owner "$0"' "/dumps/$(basename "$newest")" 2>&1 | sed 's/^/  pg_restore: /'
got=$(sql "select count(*) from acks")
say "rows after the restore: $got (before the dump: $R)"
[ "$got" = "$R" ] || fail "the restore holds $got rows, the dump $R"

step "end"
nx 0 delete workload pg-backup --tenant $T
nx 0 delete workload pg --tenant $T
PASSED=1
say ""
say "PASS"
