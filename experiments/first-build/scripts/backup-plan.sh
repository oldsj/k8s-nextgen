#!/usr/bin/env bash
# backup-plan.sh: plan and view say what is backed up and what is not
# (plans/lose-the-machine.md, slice L2).
#
#   scripts/backup-plan.sh
#   NEXTGEN=/path/to/nextgen scripts/backup-plan.sh    # a prebuilt binary
#
# Everything runs on this machine: one server on loopback. No node is needed, and no machine
# is used: nothing here takes a backup, it only reads what plan, view and status say.
#
# The rows that need a backup target in the store (L2.2, L2.3, L2.4 and the backed-up count of
# L2.6) can run only once a valid target is accepted. Release 10 refuses one with P0525 until
# controller:backups runs (plans/release-10-shapes.md, section 5, shape 3; L1 lifts it). On a
# build that refuses it, those rows print GAP with the reason and the rest still run; the
# script passes. On a build that accepts it, every row runs.
#
# It needs bash 3.2 and python3, prints each row's result, and on any failure prints the step
# and exits 1.
#
# What it relies on from nextgen:
#   - plan's lines under an object, indented four spaces; its warnings "warning[CODE]: ...";
#     its refusals "error[CODE] NAME: ...", exit 2;
#   - `view volume NAME --tenant T`; `status --field` backup_target, volumes_backed_up,
#     volumes_backup_off, volumes_no_target, last;
#   - `secret set`, `get`, `history --id`, `log read --dir`.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/backup-plan.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
TOK=$WORK/tokens
D=$WORK/main
STEP="" PID="" PASSED=0 OUT="" CODE=0 TOKEN_owner="" GAPS=0 SHOWN=0
ALL=$WORK/all-output # every line nextgen printed, for L2.7

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	[ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null
	sleep 0.3
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

start() {
	local i=0
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	PID=$!
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s: $(tail -3 "$D.err")"
		sleep 0.1
	done
}
# nx WANT ARGS...: nextgen ARGS with the owner's token, exiting WANT (or any).
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	printf '%s\n' "$OUT" >>"$ALL"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
fig() { nx 0 status --field "$1"; printf '%s' "$OUT"; }
pass() { SHOWN=$((SHOWN + 1)); say "PASS $*"; }
gap() { GAPS=$((GAPS + 1)); say "GAP $1: needs a backup target in the store; $WHY"; }
show() { say "$OUT" | sed 's/^/    /'; }
# cs FILE CHANGE...: a changeset of the changes given as JSON objects.
cs() {
	local f=$1
	shift
	python3 -I -c 'import json, sys; print(json.dumps({"changes": [json.loads(a) for a in sys.argv[1:]]}))' "$@" >"$f"
}
vol() { # vol NAME [EXTRA-FIELDS-JSON]: a put of a pinned volume of 1 GiB
	local extra=${2:-}
	[ -n "$extra" ] || extra='{}'
	python3 -I -c 'import json, sys; f = {"class": "pinned", "size": "1Gi"}; f.update(json.loads(sys.argv[2])); print(json.dumps({"op": "put", "kind": "volume", "name": sys.argv[1], "fields": f}))' "$1" "$extra"
}
del() { printf '{"op":"delete","kind":"%s","name":"%s"}' "$1" "$2"; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi

# ======================================================================================
step "0 A fresh store, a tenant and the target's credential"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
[ -n "$TOKEN_owner" ] || fail "token add printed no token"
start
cs "$WORK/home.json" '{"op":"put","kind":"tenant","name":"home","fields":{"description":"made by scripts/backup-plan.sh"}}'
nx 0 apply -f "$WORK/home.json" --tenant root
# Markers that must never be printed (L2.7): the credential's user and password, and the root key.
USER_MARK=bp-user-$$-7f3a
PASS_MARK=bp-pass-$$-c91e-not-a-real-password
printf '{"username":"%s","password":"%s"}' "$USER_MARK" "$PASS_MARK" >"$WORK/cred"
nx 0 secret set backup-cred --tenant root <"$WORK/cred"
rm -f "$WORK/cred"
[ -s "$D.secrets.key" ] || fail "the server made no root key file at $D.secrets.key"

# ======================================================================================
step "L2.1 No target: the plan of a new volume warns W0302"
cs "$WORK/c.json" "$(vol pg-data)"
nx 0 plan -f "$WORK/c.json" --tenant home
show
need "warning[W0302]: volume pg-data in root/home: no backup target is declared, so its data will be on one disk only" "the plan of a new volume with no target"
need "declare a backup_target named default in the root tenant" "W0302"
need "say backup: off on the volume" "W0302"
nx 0 apply -f "$WORK/c.json" --tenant home
need "warning[W0302]: volume pg-data in root/home" "the apply of a new volume with no target"
# A later change that touches the volume warns again; a volume declared off does not.
cs "$WORK/c.json" "$(vol pg-data '{"backup_every":"12h"}')"
nx 0 plan -f "$WORK/c.json" --tenant home
need "warning[W0302]: volume pg-data in root/home" "the plan of a change to a volume with no target"
cs "$WORK/c.json" "$(vol scratch '{"backup":"off"}')"
nx 0 plan -f "$WORK/c.json" --tenant home
lacks "W0302" "the plan of a volume declared off"
need "not backed up: the volume says backup: off" "the plan of a volume declared off"
nx 0 apply -f "$WORK/c.json" --tenant home
pass "L2.1 with no target declared, the plan of a new volume warns [no-backup]: the data will be on one disk only, and names the two ways on (declare a target; say backup off)"

# ======================================================================================
step "L2.6 (no target) status counts, and view volume"
[ "$(fig backup_target)" = none ] || fail "status backup_target is $(fig backup_target), want none"
[ "$(fig volumes_backed_up)" = 0 ] || fail "volumes_backed_up is $(fig volumes_backed_up), want 0"
[ "$(fig volumes_backup_off)" = 1 ] || fail "volumes_backup_off is $(fig volumes_backup_off), want 1"
[ "$(fig volumes_no_target)" = 1 ] || fail "volumes_no_target is $(fig volumes_no_target), want 1"
nx 0 view volume pg-data --tenant home
show
need "backup    on, every 1h, keep 336; no backup target is declared, so its data is on one disk only (W0302)" "view volume with no target"
need "newest    none: no good backup of it is recorded" "view volume"
need "next due  none: nothing backs it up" "view volume with no target"
nx 0 view volume scratch --tenant home
need "backup    off, as the volume says" "view volume of a volume declared off"
need "next due  none: backup is off" "view volume of a volume declared off"

# ======================================================================================
step "Is a backup target accepted by this build?"
cs "$WORK/target.json" '{"op":"put","kind":"backup_target","name":"default","fields":{"address":"https://backup.test:8000/cluster","credential":"backup-cred"}}'
nx any plan -f "$WORK/target.json" --tenant root
show
TARGET=0
if [ "$CODE" = 2 ] && has "error[P0525] default:"; then
	WHY="this build refuses a valid backup target with P0525 until controller:backups runs (plans/lose-the-machine.md, L1)"
	say "the target is refused with P0525: the rows that need one are gaps"
else
	[ "$CODE" = 0 ] || fail "the plan of a valid backup target exited $CODE"
	need "backs up 1 volumes, in every tenant; 1 say backup: off and are not" "the plan of the target"
	nx 0 apply -f "$WORK/target.json" --tenant root
	TARGET=1
fi

if [ $TARGET = 1 ]; then
	# ==================================================================================
	step "L2.2 With a target: where, how often, how many; a volume off is listed as off"
	cs "$WORK/c.json" "$(vol pg-dump)" "$(vol media '{"backup_every":"1h","backup_keep":30}')" "$(vol cache '{"backup":"off"}')"
	nx 0 plan -f "$WORK/c.json" --tenant home
	show
	lacks "W0302" "the plan of new volumes with a target"
	need "backed up to https://backup.test:8000/cluster, in repository https://backup.test:8000/cluster/root.home.pg-dump, every 1h; 336 good backups wanted" "the plan of pg-dump"
	need "in repository https://backup.test:8000/cluster/root.home.media, every 1h; 30 good backups wanted" "the plan of media"
	need "not backed up: the volume says backup: off" "the plan of cache"
	nx 0 apply -f "$WORK/c.json" --tenant home
	pass "L2.2 with a target, the plan of a new volume says where it is backed up, how often and how many are wanted; a volume declared off is listed as off, by its own words"

	# ==================================================================================
	step "L2.3 Turning backup off on a backed-up volume"
	cs "$WORK/c.json" "$(vol pg-dump '{"backup":"off"}')"
	nx 0 plan -f "$WORK/c.json" --tenant home
	show
	need "backup turned off: the target holds 0 backups of it in repository https://backup.test:8000/cluster/root.home.pg-dump (none has been listed yet); they stay there, and no new one is made" "the plan of backup off"
	pass "L2.3 a change that turns backup off on a backed-up volume says how many backups the target holds, that they stay, and that no new one is made"

	# ==================================================================================
	step "L2.4 Deleting the target while volumes are backed up to it; deleting a volume"
	nx 0 status --field last
	B4=$OUT
	cs "$WORK/c.json" "$(del backup_target default)"
	nx 2 plan -f "$WORK/c.json" --tenant root
	show
	need "error[R0904] default: 3 volumes are backed up to the target, which this change deletes" "the plan of the target's delete"
	need "the volumes: root/home/media, root/home/pg-data, root/home/pg-dump" "R0904"
	nx 2 apply -f "$WORK/c.json" --tenant root
	need "error[R0904]" "the apply of the target's delete"
	[ "$(fig last)" = "$B4" ] || fail "the refused delete moved the index from $B4 to $(fig last)"
	cs "$WORK/c.json" "$(del volume media)"
	nx 0 plan -f "$WORK/c.json" --tenant home
	show
	need "its backups stay at the target, in repository https://backup.test:8000/cluster/root.home.media: deleting the volume removes none of them" "the plan of a volume's delete"
	pass "L2.4 deleting the target while volumes are backed up to it is refused and names them; deleting a volume says its backups stay at the target and names the repository"
else
	gap "L2.2 with a target, the plan of a new volume says where it is backed up, how often and how many are wanted"
	say "PASS L2.2 (in part) a volume declared off is listed as off, by its own words (shown in L2.1 with no target)"
	gap "L2.3 a change that turns backup off on a backed-up volume"
	gap "L2.4 deleting the target while volumes are backed up to it; deleting a volume backed up to it"
	cs "$WORK/c.json" "$(del volume scratch)"
	nx 0 plan -f "$WORK/c.json" --tenant home
	need "no backup of it is kept anywhere: no backup target is declared" "the plan of a volume's delete with no target"
	say "  with no target, the plan of a volume's delete says: $(say "$OUT" | grep -F 'no backup of it' | sed 's/^ *//')"
fi

# ======================================================================================
step "L2.5 A change of class keeps the backup fields; the plan says the new class has no way to be backed up"
cs "$WORK/c.json" "$(vol pg-data '{"class":"portable","backup_every":"12h"}')"
nx 2 plan -f "$WORK/c.json" --tenant home
show
need "warning[W0303]: volume pg-data in root/home: class portable has no way to be backed up yet" "the plan of a change of class"
need "its backup fields are kept as declared (backup on, every 12h, keep 336)" "the plan of a change of class"
need "error[R0305] pg-data.class:" "the plan of a change of class"
nx 2 apply -f "$WORK/c.json" --tenant home
nx 0 get volume pg-data --tenant home --field class
[ "$OUT" = pinned ] || fail "pg-data's class after the refused change: $OUT"
nx 0 get volume pg-data --tenant home --field backup
[ "$OUT" = on ] || fail "pg-data's backup after the refused change: $OUT"
pass "L2.5 a change of a volume's class keeps its backup fields; the plan says the new class has no way to be backed up yet (shown at plan only: Pinned is the one class a node makes, and a change of class is refused, R0305)"

# ======================================================================================
step "L2.6 status counts, and view volume"
if [ $TARGET = 1 ]; then
	# pg-data and media on, with the target; scratch and cache off; pg-dump still on (L2.3 was a plan).
	want="https://backup.test:8000/cluster 3 2 0"
else
	want="none 0 1 1"
fi
got="$(fig backup_target) $(fig volumes_backed_up) $(fig volumes_backup_off) $(fig volumes_no_target)"
[ "$got" = "$want" ] || fail "status backup_target, volumes_backed_up, volumes_backup_off, volumes_no_target: $got, want $want"
say "status: backup_target, backed up, off, no target: $got"
nx 0 view volume pg-data --tenant home
show
need "newest    none: no good backup of it is recorded" "view volume"
need "  next due  " "view volume"
if [ $TARGET = 1 ]; then
	need "backup    on, every 1h, keep 336, to https://backup.test:8000/cluster, in repository https://backup.test:8000/cluster/root.home.pg-data" "view volume with a target"
	pass "L2.6 status says how many volumes are backed up, how many are off and how many have no target; view volume says the newest good backup and the next due time (none recorded: nothing writes a backup's record before L1)"
else
	gap "L2.6 (the backed-up count with a target)"
	pass "L2.6 (in part) status says how many volumes are backed up (0), off and with no target; view volume says the newest good backup and the next due time (none: nothing writes a backup's record before L1)"
fi

# ======================================================================================
step "L2.7 Nothing of a credential or a key in any plan, view, status, history or log line"
nx 0 get secret backup-cred --tenant root --field id
SID=$OUT
nx 0 history --id "$SID"
nx 0 get volume pg-data --tenant home --field id
nx 0 history --id "$OUT"
if [ $TARGET = 1 ]; then
	nx 0 get backup_target default --tenant root --field id
	nx 0 history --id "$OUT"
	nx 0 get backup_target default --tenant root
fi
nx 0 status
"$BIN" log read --dir "$D" >>"$ALL" 2>&1 || fail "log read"
KEY=$(tr -d '\n' <"$D.secrets.key")
for f in "$ALL" "$D.out" "$D.err"; do
	for m in "$USER_MARK" "$PASS_MARK" "$KEY"; do
		grep -qF -- "$m" "$f" && fail "$(basename "$f") holds a credential's or the root key's bytes"
	done
done
say "searched $(wc -l <"$ALL" | tr -d ' ') lines of plans, applies, views, status, history and the store's log, and the server's own output: no credential user or password, no root key"
pass "L2.7 nothing of a credential or a key is in any plan, view, status, history or log line"

PASSED=1
say ""
if [ $GAPS -gt 0 ]; then
	say "PASS all steps ($SHOWN rows shown, $GAPS gaps: $WHY)"
else
	say "PASS all steps"
fi
