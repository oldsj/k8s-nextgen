#!/usr/bin/env bash
# restore-hold.sh: a restore from a dump with the hold (plans/recoverable.md, C1, the second
# half; "Build log: C1b"). The hold-and-restore steps of scripts/home-restore-drill.sh, on their
# own: the drill loses and remakes a machine's volume group, this uses the test bed's.
#
#   . ../local.env; export STAGE4_VM; scripts/restore-hold.sh    # the laptop's test VM
#
# On a Linux machine with runsc, run as root, it runs in place. On the laptop it builds
# the Linux binary and runs itself inside the machine named by STAGE4_VM, as scripts/hold.sh
# does; without STAGE4_VM it says SKIP. It refuses on a machine marked live, or where a nextgen
# server or agent is running, and it never creates, starts or stops a machine.
#
# Its own server and agent, by hand in a work directory. Its volumes are in the test bed's
# volume group, ngtestbed (scripts/home-trial/testbed.sh), as scripts/recoverable.sh's are:
# when the group is not there the script brings the test bed up, which installs lvm2 and the
# test bed's other packages, and takes it down at the end, which purges what it installed; when
# it is there the script removes only the volumes it made. pg, its dump workload pg-backup and the
# writer pg-writer from examples/postgres, as they are. The writer prints "ack N" only after row
# N commits. A dump is taken on demand (the file /dumps/now), and the writer goes on past it.
# Then, in the order a person restores a database:
#
#   1. the writer is held by a changeset that names it ("hold": "recovering"), before anything
#      touches the database; pg and pg-backup go on running;
#   2. a restore that fails (the dump without its last 64 bytes: pg_restore reads its table of
#      contents, drops and makes the tables, then fails reading the data) leaves the writer
#      held, says so, and leaves the database as it was: pg_restore runs as one transaction;
#   3. the dump is restored through pg: pg_restore runs in pg's own instance and reads the dump
#      on standard input, with --clean --if-exists --single-transaction; the rows are the
#      dump's, and the rows written after the dump are gone;
#   4. held a while longer, the writer writes nothing;
#   5. the original declaration (writer.json, which names no hold) applied again while held is
#      refused (P0523), and nothing starts;
#   6. the hold is lifted by a changeset that names "hold": "none", and the writer goes on from
#      the dump's last row, with no gap.
#
# Images go into the run's own cache, kept between runs (RESTORE_HOLD_IMAGES, default
# /var/tmp/nextgen-restore-hold-images on the machine); when Docker Hub refuses the pull, or
# RESTORE_HOLD_MIRROR=1, the same image is copied from mirror.gcr.io under Docker Hub's name.
# Remove that folder by hand when done with the script.
#
# What it relies on from nextgen, beyond scripts/hold.sh's list: `secret generate`, `get volume
# NAME --field id`, the agent's volumes at DIR/volumes/ID/data and each execution's log at
# DIR/exec/INSTANCE-GENERATION/log, and runsc's root at /run/nextgen/runsc.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
skip() { say "SKIP restore-hold: $*"; exit 0; }
CACHE=${RESTORE_HOLD_IMAGES:-/var/tmp/nextgen-restore-hold-images}
IMAGE=docker.io/library/postgres:17.12-alpine3.25
EX=$ROOT/examples/postgres
VG=ngtestbed
TB=$ROOT/scripts/home-trial/testbed.sh

# ---- the laptop's half ----
if [ "${RESTORE_HOLD_INSIDE:-0}" != 1 ] && ! { [ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ]; }; then
	command -v orb >/dev/null 2>&1 || skip "no orb, and this is not a Linux machine run as root"
	VM=${STAGE4_VM:-}
	[ -n "$VM" ] || skip "STAGE4_VM is not set (export it from experiments/local.env)"
	case $VM in nextgen-*) ;; *) say "FAIL: STAGE4_VM must start with nextgen-" >&2; exit 1 ;; esac
	st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
	[ "$st" = running ] || skip "the machine named by STAGE4_VM is ${st:-not there}; this script does not start it"
	case $(orb -m "$VM" uname -m) in aarch64 | arm64) ARCH=arm64 ;; x86_64 | amd64) ARCH=amd64 ;; *) skip "neither arm64 nor amd64" ;; esac
	# A new name each run: the machine sees the laptop's folder through a share that can serve
	# a file rebuilt in place as it was before. The machine checks the hash of its copy.
	BINL=$ROOT/bin/nextgen-restore-hold-linux-$ARCH-$$
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; rm -f "$BINL"; exit 1; }
	SUM=$(shasum -a 256 "$BINL" | cut -d' ' -f1)
	say "running inside the machine named by STAGE4_VM"
	orb -m "$VM" -u root env RESTORE_HOLD_INSIDE=1 NEXTGEN="$BINL" NEXTGEN_SHA256="$SUM" TMPDIR=/var/tmp \
		RESTORE_HOLD_IMAGES="$CACHE" RESTORE_HOLD_MIRROR="${RESTORE_HOLD_MIRROR:-0}" bash "$ROOT/scripts/restore-hold.sh"
	rc=$?
	rm -f "$BINL"
	exit $rc
fi

# ---- Linux, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
command -v runsc >/dev/null 2>&1 || { say "FAIL: needs runsc" >&2; exit 1; }
command -v skopeo >/dev/null 2>&1 || [ -n "${RESTORE_HOLD_IMAGES:-}" ] || { say "FAIL: needs skopeo for the image" >&2; exit 1; }
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }
BIN0=${NEXTGEN:-}
[ -n "$BIN0" ] && [ -x "$BIN0" ] || { say "FAIL: NEXTGEN must name the Linux binary" >&2; exit 1; }
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/restore-hold.XXXXXX")
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
T=home NODE=node-a
RS="runsc --root /run/nextgen/runsc"
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 TBOURS=0 LVS0=""
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
# The volumes this run made: the agent's, in the group, that were not there at the start.
ours() { command -v lvs >/dev/null 2>&1 || return 0; lvs --noheadings -o lv_name $VG 2>/dev/null | tr -d ' ' | grep '^ngv-' | grep -vxF -e "${LVS0:-none}"; }
cleanup() {
	local p
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ -x "$WORK/nextgen" ] && "$WORK/nextgen" agent clean 2>&1 | tail -1
	for lv in $(ours); do
		umount -q "/dev/$VG/$lv" 2>/dev/null
		lvremove -qq -y "$VG/$lv" >/dev/null 2>&1 || say "could not remove $VG/$lv"
	done
	if [ "$TBOURS" = 1 ]; then bash "$TB" down >/dev/null 2>&1 && say "the test bed is down" || say "testbed.sh down failed"; fi
	umount /run/nextgen/secrets 2>/dev/null
	# What agent clean leaves and the agent makes again at its next start, removed as
	# scripts/hold.sh removes it, and only when this run made it.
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

# The binary is copied once: a file the laptop has just built in a shared folder can be
# unreadable inside the machine for a moment. With NEXTGEN_SHA256, the copy must have it.
for _ in 1 2 3 4 5 6 7 8 9 10; do
	cp "$BIN0" "$WORK/nextgen" 2>/dev/null && { [ -z "${NEXTGEN_SHA256:-}" ] || [ "$(sha256sum "$WORK/nextgen" | cut -d' ' -f1)" = "$NEXTGEN_SHA256" ]; } && break
	rm -f "$WORK/nextgen"
	sleep 1
done
[ -x "$WORK/nextgen" ] || fail "cannot copy $BIN0${NEXTGEN_SHA256:+ with the hash $NEXTGEN_SHA256}"
BIN=$WORK/nextgen

nx() { # nx WANT ARGS...: WANT an exit code, or any
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
vf() { nx 0 view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
is() { local got; got=$(vf "$1" "$2"); [ "$got" = "$3" ] || fail "${4:-$1}: $2 is \"$got\", want \"$3\""; }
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
sql() { $RS exec "$(eid pg)" psql -U postgres -d app -Atc "$1" 2>&1; }
# acked LOG: the writer's last acknowledged row in that execution's log.
acked() { sed -n 's/^ack //p' "$1" 2>/dev/null | tail -1; }
rows() { sql "select count(*) || ' ' || coalesce(max(n), 0) from acks"; } # "COUNT MAX"
at() { nx 0 apply -f "$1" --tenant $T; need committed "$1"; }
seed_image() {
	local t m
	t=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
	grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$CACHE/index.json" 2>/dev/null && { say "image $IMAGE is in the run's cache"; return 0; }
	mkdir -p "$CACHE"
	if [ "${RESTORE_HOLD_MIRROR:-0}" != 1 ]; then
		if skopeo copy "docker://$IMAGE" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
			say "image $IMAGE pulled from Docker Hub into the run's cache"
			return 0
		fi
		say "Docker Hub refused $IMAGE: $(tail -1 "$WORK/pull.out" | cut -c1-160)"
	fi
	m=mirror.gcr.io/library/${IMAGE#docker.io/library/}
	skopeo copy "docker://$m" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "copying $m: $(tail -2 "$WORK/pull.out")"
	say "image $IMAGE taken from $m into the run's cache, under Docker Hub's name"
}

STEP=setup
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
seed_image
if ! { command -v vgs >/dev/null 2>&1 && vgs $VG >/dev/null 2>&1; }; then
	TBOURS=1
	bash "$TB" up >"$WORK/tb.env" 2>"$WORK/tb.err" || fail "testbed.sh up: $(tail -3 "$WORK/tb.err")"
	say "the test bed is up, for its volume group $VG"
fi
LVS0=$(lvs --noheadings -o lv_name $VG 2>/dev/null | tr -d ' ')
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.tls-addr" ] && [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1)); [ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "https://$(cat "$D/nextgen.tls-addr")" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" --volume-group $VG >>"$A.out" 2>&1 &
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/restore-hold.sh"}}]}' $T >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
nx 0 secret generate pg password --tenant $T
at "$EX/postgres.json"
waitv 300 pg ready ready
waitv 120 pg-backup ready ready
at "$EX/writer.json"
waitv 120 pg-writer ready ready
W1=$A/exec/$(eid pg-writer)/log
i=0
until [ "$(acked "$W1")" -ge 50 ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 120 ] && fail "the writer acknowledged \"$(acked "$W1")\" rows in 120 s"; sleep 1; done
DUMPS=$A/volumes/$(nx 0 get volume pg-dumps --tenant $T --field id && say "$OUT")/data
[ -d "$DUMPS" ] || fail "no $DUMPS on the node"
n0=$(grep -c 'restore test ok' "$DUMPS/report" 2>/dev/null)
touch "$DUMPS/now"
i=0
until [ "$(grep -c 'restore test ok' "$DUMPS/report" 2>/dev/null)" -gt "${n0:-0}" ]; do
	i=$((i + 1))
	grep -q FAILED "$DUMPS/report" 2>/dev/null && fail "the dump failed: $(tail -2 "$DUMPS/report")"
	[ $i -ge 180 ] && fail "no dump in 180 s"
	sleep 1
done
line=$(grep 'restore test ok' "$DUMPS/report" | tail -1)
DUMP=$(say "$line" | sed -n 's/.*restore test ok \([^:]*\): .*/\1/p')
DROWS=$(say "$line" | sed -n 's/.*acks \([0-9][0-9]*\).*/\1/p')
[ -n "$DUMP" ] && [ -f "$DUMPS/$DUMP" ] && [ -n "$DROWS" ] || fail "cannot read the dump's name and rows from \"$line\""
i=0
until [ "$(acked "$W1")" -ge $((DROWS + 20)) ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 60 ] && fail "the writer did not go 20 rows past the dump's $DROWS"; sleep 0.5; done
say "pg, pg-backup and the writer ready; the dump $DUMP holds $DROWS rows (its restore test says so); the writer goes on past it: acknowledged $(acked "$W1")"

step "1. The writer is held by a changeset that names it"
sed 's/"fields": {/"fields": {"hold": "recovering", /' "$EX/writer.json" >"$WORK/writer-held.json"
grep -q '"hold": "recovering"' "$WORK/writer-held.json" || fail "could not write the hold into writer.json's changeset"
GW=$(vf pg-writer instance.generation)
at "$WORK/writer-held.json"
waitv 60 pg-writer instance.state held
is pg-writer hold recovering
is pg-writer hold.by owner
waitv 30 pg-writer diagnosis.code R0113
MROWS=$(rows)
LAST=$(acked "$W1")
case $MROWS in *" "*) ;; *) fail "cannot count the rows: $MROWS" ;; esac
[ "${MROWS#* }" -ge "$LAST" ] || fail "the table's highest row ${MROWS#* } is below the last acknowledged $LAST"
for w in pg pg-backup; do is $w ready ready "$w, while the writer is held"; done
nx 0 view workload pg-writer --tenant $T
say "$OUT" | sed -n '/^  hold /p; /^  now /p' | sed 's/^/   /'
say "1. one changeset holds pg-writer: held at generation $GW, R0113 open, set by owner; pg and pg-backup ready; the table has rows ${MROWS% *} (highest ${MROWS#* }, last acknowledged $LAST), $((${MROWS#* } - DROWS)) of them after the dump"
say "PASS 1 the writer is held by a changeset that names it, before anything touches the database"

# restore FILE: the dump restored through pg, in pg's own instance, from standard input, as one
# transaction. It prints pg_restore's last line and returns its exit code.
restore() {
	local rc
	$RS exec "$(eid pg)" pg_restore -U postgres -d app --clean --if-exists --single-transaction --no-owner <"$1" >"$WORK/restore.out" 2>&1
	rc=$?
	tail -1 "$WORK/restore.out"
	return $rc
}

step "2. A restore that fails leaves the writer held, and says so"
size=$(wc -c <"$DUMPS/$DUMP" | tr -d ' ')
head -c $((size - 64)) "$DUMPS/$DUMP" >"$WORK/cut.dump"
if why=$(restore "$WORK/cut.dump"); then
	fail "pg_restore of the dump without its last 64 bytes exited 0: $why"
fi
say "   the restore of the cut dump failed: $why"
say "   so the hold is not lifted: pg-writer stays held (recovering)"
is pg-writer instance.state held "pg-writer, after the failed restore"
is pg-writer hold recovering "pg-writer, after the failed restore"
is pg-writer instance.generation "$GW" "pg-writer, after the failed restore"
is pg-writer diagnosis.code R0113 "pg-writer, after the failed restore"
R2=$(rows)
[ "$R2" = "$MROWS" ] || fail "the failed restore changed the table: rows \"$MROWS\" before, \"$R2\" after; it should have run as one transaction"
say "2. pg_restore of the dump without its last 64 bytes (its table of contents whole, its data cut) exited non-zero (\"$why\"); the writer is still held at generation $GW with R0113 open; the table is as it was (rows ${R2% *}, highest ${R2#* }): the restore ran as one transaction"
say "PASS 2 a restore that fails leaves the writer held and says so, and the database as it was"

step "3. The dump restored through pg, from standard input"
t0=$(date +%s)
why=$(restore "$DUMPS/$DUMP") || fail "pg_restore of $DUMP failed: $why; the writer stays held"
R3=$(rows)
[ "$R3" = "$DROWS $DROWS" ] || fail "after the restore the table has rows \"$R3\" (count, highest), want \"$DROWS $DROWS\", the dump's"
say "3. pg_restore ran in pg's own instance and read $DUMP on standard input, in $(($(date +%s) - t0)) s; the table has rows 1 to $DROWS, the dump's; rows $((DROWS + 1)) to ${MROWS#* }, written after the dump, are gone"
say "PASS 3 the dump restored through pg: the rows are the dump's"

step "4. Held while the data comes back, the writer writes nothing"
sleep 5
R4=$(rows)
[ "$R4" = "$DROWS $DROWS" ] || fail "rows went from \"$DROWS $DROWS\" to \"$R4\" while the writer was held"
is pg-writer instance.state held
is pg-writer instance.generation "$GW" "pg-writer, while held"
[ "$(acked "$W1")" = "$LAST" ] || fail "the held writer's log has acks past $LAST: $(acked "$W1")"
say "4. through the failed restore, the restore and 5 s after it: no row written (rows $DROWS, highest $DROWS), the writer's last acknowledgement still $LAST, generation $GW"
say "PASS 4 a held writer writes nothing while the restore runs"

step "5. The original declaration applied again while held is refused, and nothing starts"
nx 0 status --field applied
A0=$OUT
for verb in plan apply; do
	nx 2 "$verb" -f "$EX/writer.json" --tenant $T
	need "error[P0523] pg-writer.hold: pg-writer is held: recovering since " "$verb of writer.json"
	has committed && fail "$verb of writer.json committed: $OUT"
done
REFUSED=$(say "$OUT" | grep -m1 'error\[P0523\]')
nx 0 status --field applied
[ "$OUT" = "$A0" ] || fail "the refused apply wrote: applied $A0, then $OUT"
sleep 2
is pg-writer instance.state held "pg-writer, 2 s after the refused apply"
is pg-writer instance.generation "$GW" "pg-writer, after the refused apply"
R5=$(rows)
[ "$R5" = "$DROWS $DROWS" ] || fail "rows went from \"$DROWS $DROWS\" to \"$R5\" after the refused apply"
say "   $REFUSED" | cut -c1-240
say "5. writer.json, which names no hold, applied again: plan and apply exit 2 with P0523; applied stays $A0; the writer still held at generation $GW and the rows still $DROWS"
say "PASS 5 the original declaration applied again during the restore is refused (P0523), and nothing starts"

step "6. The lift: a changeset that names \"hold\": \"none\"; the writer goes on from the dump's last row"
sed 's/"fields": {/"fields": {"hold": "none", /' "$EX/writer.json" >"$WORK/writer-lift.json"
nx 0 plan -f "$WORK/writer-lift.json" --tenant $T
need "starts: instance pg-writer/0, placed again as a new generation now that the hold (recovering) is lifted" "the plan of the lift"
at "$WORK/writer-lift.json"
waitv 60 pg-writer instance.generation $((GW + 1))
waitv 120 pg-writer ready ready
is pg-writer hold none
waitv 30 pg-writer diagnosis.code ""
W2=$A/exec/$(eid pg-writer)/log
i=0
until [ "$(acked "$W2")" -ge $((DROWS + 20)) ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 120 ] && fail "the writer acknowledged \"$(acked "$W2")\" rows in 120 s after the lift"; sleep 0.5; done
FROM=$(sed -n 's/^writer: from //p' "$W2" | head -1)
[ "$FROM" = "$DROWS" ] || fail "the writer says \"writer: from $FROM\" after the lift, want $DROWS"
FIRST=$(sed -n 's/^ack //p' "$W2" | head -1)
[ "$FIRST" = $((DROWS + 1)) ] || fail "the writer's first acknowledgement after the lift is $FIRST, want $((DROWS + 1))"
R6=$(rows)
[ "${R6% *}" = "${R6#* }" ] || fail "the rows have a gap after the lift: count ${R6% *}, highest ${R6#* }"
say "6. lifted: the plan said what starts; the writer runs generation $((GW + 1)): \"writer: from $FROM\", then ack $FIRST to $(acked "$W2"); the table has rows 1 to ${R6#* } with no gap"
say "PASS 6 after the lift the rows are the dump's and the writer goes on from its last row, with no gap"

STEP=end
PASSED=1
say ""
say "restore-hold.sh: 6 of 6 passed"
