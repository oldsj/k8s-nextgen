#!/usr/bin/env bash
# release-13.d/now.sh, run by scripts/release-13.sh: group N, a backup now (plans/release-13.md,
# slice N). Each PASS line is the plan's, word for word, with what was seen in brackets after it.
#
#   scripts/release-13.sh N
#   NEXTGEN=/path/to/nextgen scripts/release-13.sh N     # a prebuilt binary; no vet, no build
#
# Everything runs on this computer: a server on loopback, at one port kept for every start so
# that N.7 can start it again where the waiting command still dials it, and one fake node,
# fake-a, with a fake backup target (its DIR/backup-target). The server runs at the default
# period, an hour, so once each volume has its first backup a run is ordered only by an ask.
# Tenant t1 holds volumes db and files and workloads db (mounts db) and web (mounts files,
# calls db): one backup set. Tenant t4 holds the volumes N.4 refuses. N.4's first check, with
# no target, runs before the target is set; its PASS line is printed in its place.
# Each ask that should be refused waits at most 20 s, so that a break of a refusal ends there
# (exit 6) and not after the default 10 minutes.
#
# N.6 has no systemd. A loop in this script stands in for nextgen-backup-request.path and
# nextgen-backup.service: when backup.request is beside the store, it runs the service's first
# ExecCondition line, with /var/lib/nextgen/server read as the store's directory here, and then
# writes backup.last as `backup push` does, ok or failed with one line. The path unit and the
# real service are not run here.
#
# It needs bash 3.2 and python3, works in a fresh temporary directory kept on failure and removed
# on a pass, runs the server with the test hooks (an undeclared read by a controller fails it),
# and on any failure prints the step and exits 1. No token is on a command line.
#
# What it relies on from nextgen:
#   - `backup now`'s lines: "asked for a backup now of NAMES, by PERSON at TIME (ask ID; ...)",
#     "its backup set: NAMES, on node N, backed up together", "NAME: backup ID taken TIME in set
#     S", "one time: TIME, for every volume", "NAME: the run failed: LINE", "one time: TIME, for
#     NAMES only; NAMES has no backup of that time", "the control plane no longer holds ask ID ...:
#     asking again", "the store's backup ID is at the target, taken TIME (backup.last)" and
#     "the store's backup failed at TIME: LINE (backup.last)"; its exits 0, 1, 2 and 6;
#   - P0526's words, "error[P0526] a backup of T/NAME cannot be taken now: REASON";
#   - controller:backups's reasons "orders set run R ..." or "orders run R ...", and "for a
#     backup now asked by PERSON";
#   - `decisions --from INDEX --tenant T`, `status --field generation|applied|undeclared_reads`,
#     `get volume_backup NAME --tenant T --field F`, `view volume NAME --tenant T`;
#   - `volume restore NAMES --tenant T --from TIME` and its test hook NEXTGEN_TEST_RESTORE_EXIT;
#   - the fake node's DIR/backup-target and DIR/backup-script ("volume NAME failed:LINE" for one
#     member), and backup.last's fields time, id, ok and error.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ALL="N"
WANT=${*:-$ALL}
for g in $WANT; do
	case " $ALL " in *" $g "*) ;; *)
		echo "usage: scripts/release-13.sh [$ALL]...: no group $g" >&2
		exit 2
		;;
	esac
done
say() { printf '%s\n' "$*"; }

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-13-now.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
D=$WORK/main A=$WORK/fake-a TGT=$WORK/target TOK=$WORK/tokens
STEP="" PID="" APID="" SPID="" P1="" P2="" P7="" PASSED=0 OUT="" CODE=0 TOKEN_owner="" TOKEN_reader="" PORT=""
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a nested read of the store was reported: $(head -3 "$NEXTGEN_READ_CHECK")" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/nested-reads
cleanup() {
	local p
	for p in $P1 $P2 $P7 $SPID $APID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $P1 $P2 $P7 $SPID $APID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

start() { # start: the server, at the port kept for every start
	local i=0
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --listen "127.0.0.1:$PORT" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	PID=$!
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s: $(tail -3 "$D.err")"
		sleep 0.1
	done
}
stop() { kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
fake_up() { # fake_up: fake-a, until the server welcomes it
	local n end=$((SECONDS + 30))
	mkdir -p "$A"
	touch "$A.log"
	n=$(grep -c "welcomed " "$A.log")
	NEXTGEN_TOKEN="$(cat "$WORK/token.fake-a")" "$BIN" fake run --server "http://127.0.0.1:$PORT" --node fake-a --dir "$A" >>"$A.log" 2>&1 &
	APID=$!
	until [ "$(grep -c "welcomed " "$A.log")" -gt "$n" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "fake-a was not welcomed within 30 s: $(tail -3 "$A.log")"
		sleep 0.2
	done
}
fake_down() { kill -TERM "$APID" 2>/dev/null; wait "$APID" 2>/dev/null; APID=""; }
inlog() { # inlog SECS FILE TEXT: until TEXT is in FILE
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2" 2>/dev/null)"
		sleep 0.2
	done
}
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
nxr() { # nxr WANT ARGS...: as nx, with the reader's credential
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_reader "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
	[ "$CODE" = "$want" ] || fail "nextgen $* with the reader's credential exited $CODE, want $want: $OUT"
}
# bg FILE ARGS...: a backup now in the background, its output in FILE; prints nothing, sets BG.
bg() {
	local f=$1
	shift
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" backup now "$@" --dir "$D" >"$f" 2>&1 </dev/null &
	BG=$!
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
rec() { # rec VOLUME TENANT FIELD: the volume's record's field, unquoted; empty when there is none
	nx any get volume_backup "$1" --tenant "$2" --field "$3"
	[ "$CODE" = 0 ] && say "$OUT" | py unq
}
at() { # the store's last applied index, as decisions --from takes it
	local g
	nx 0 status --field generation
	g=$OUT
	nx 0 status --field applied
	say "$g.$OUT"
}
# orders FROM TENANT: how many decisions of controller:backups after index FROM order a run in
# TENANT, a set's or one alone.
orders() {
	nx 0 decisions --from "$1" --tenant "$2"
	say "$OUT" | py after "$1" | grep -cE "controller:backups .* orders (set )?run "
}
# noorders FROM TENANT WHEN: fails, naming the decision, when a run was ordered in TENANT after
# index FROM.
noorders() {
	local d
	nx 0 decisions --from "$1" --tenant "$2"
	d=$(say "$OUT" | py after "$1" | grep -E "controller:backups .* orders (set )?run ")
	[ -z "$d" ] || fail "a run was ordered in $2 $3: $(say "$d" | head -2 | cut -c1-240)"
}
# settled SECS TENANT VOLUME...: until each volume's record holds a backup and no run is in
# flight.
settled() {
	local end=$((SECONDS + $1)) t=$2 v ok
	shift 2
	while :; do
		ok=1
		for v in "$@"; do
			if [ -z "$(rec "$v" "$t" newest)" ] || [ -n "$(rec "$v" "$t" run)" ]; then ok=0; break; fi
		done
		[ "$ok" = 1 ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "the records of $* in $t do not each hold a backup with no run in flight within the time"
		sleep 0.2
	done
}
# field FILE PATTERN: the first group of the sed pattern in FILE's lines, or in OUT with "-".
field() {
	if [ "$1" = - ]; then say "$OUT" | sed -n "s/$2/\1/p" | head -1; else sed -n "s/$2/\1/p" "$1" | head -1; fi
}
# doc NAME CHANGE...: writes a changeset of the changes to $WORK/NAME.json and prints its path.
doc() { local n=$1; shift; py doc "$@" >"$WORK/$n.json"; say "$WORK/$n.json"; }
apply() { nx 0 apply -f "$(doc "$1" "${@:3}")" --tenant "$2"; }
py() { python3 -I "$WORK/now.py" "$@"; }

cat >"$WORK/now.py" <<'PY'
import datetime, json, os, re, socket, sys

cmd, args = sys.argv[1], sys.argv[2:]
IMAGE = "docker.io/library/busybox:1.37"

def change(spec):
    # vol:NAME | voloff:NAME | wl:NAME:PORT:MOUNTS:CALLS[:HOLD] | tenant:NAME | target:ADDR
    f = spec.split(":")
    if f[0] in ("vol", "voloff"):
        fields = {"class": "pinned", "size": "1Gi"}
        if f[0] == "voloff":
            fields["backup"] = "off"
        return {"op": "put", "kind": "volume", "name": f[1], "fields": fields}
    if f[0] == "wl":
        fields = {"image": IMAGE, "ports": [{"port": int(f[2])}]}
        if f[3]:
            fields["mounts"] = [{"volume": m, "path": "/" + m} for m in f[3].split(",")]
        if f[4]:
            fields["calls"] = f[4].split(",")
        if len(f) > 5 and f[5]:
            fields["hold"] = f[5]
        return {"op": "put", "kind": "workload", "name": f[1], "fields": fields}
    if f[0] == "tenant":
        return {"op": "put", "kind": "tenant", "name": f[1], "fields": {"description": "made by scripts/release-13.d/now.sh"}}
    if f[0] == "target":
        return {"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": ":".join(f[1:]), "credential": "backup-target"}}
    sys.exit("now.py: unknown change " + spec)

def ts(s):
    s = s.strip().strip('"')
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    m = re.match(r"^(.*T\d\d:\d\d:\d\d)(\.\d+)?(.*)$", s)
    frac = (m.group(2) or ".0")[:7]
    return datetime.datetime.fromisoformat(m.group(1) + frac + m.group(3)).timestamp()

def idx(s):
    a, b = s.split(".")
    return (int(a), int(b))

if cmd == "doc":
    print(json.dumps({"changes": [change(a) for a in args]}))
elif cmd == "unq":
    v = sys.stdin.read().strip()
    print(json.loads(v) if v.startswith('"') else v)
elif cmd == "after":  # after INDEX: the decision lines on stdin after INDEX
    for line in sys.stdin:
        f = line.split(" ", 1)
        if re.match(r"^\d+\.\d+$", f[0]) and idx(f[0]) > idx(args[0]):
            sys.stdout.write(line)
elif cmd == "port":  # a free port on loopback
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
    s.close()
elif cmd == "later":  # later A B: exit 0 when time B is after time A
    sys.exit(0 if ts(args[1]) > ts(args[0]) else 1)
elif cmd == "last":  # last FILE ANSWER: writes backup.last as backup push does, ok or failed:LINE
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    ok = args[1] == "ok"
    good = os.urandom(32).hex()
    d = {"time": now, "index": "1.9", "id": good if ok else "", "ok": ok, "error": "" if ok else args[1][len("failed:"):],
         "good_time": now if ok else "", "good_id": good if ok else ""}
    tmp = args[0] + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(d, fh)
    os.rename(tmp, args[0])
elif cmd == "idtime":  # idtime ID: the time in a version 7 identity, when it was made
    ms = int(args[0].replace("-", "")[:12], 16)
    print(datetime.datetime.fromtimestamp(ms / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z")
elif cmd == "get":  # get FILE KEY: a field of a JSON file
    v = json.load(open(args[0])).get(args[1])
    print("" if v is None else (str(v).lower() if isinstance(v, bool) else v))
else:
    sys.exit("now.py: unknown command " + cmd)
PY

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m), at the default backup period"

# ======================================================================================
step "N setup: a server, two tenants, fake-a with a fake target, t1's set with no target yet"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_reader=$("$BIN" token add --file "$TOK" --person reader --role reader | tail -1)
"$BIN" token add --file "$TOK" --node fake-a | tail -1 >"$WORK/token.fake-a"
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_reader" ] && [ -s "$WORK/token.fake-a" ] || fail "token add printed no token"
PORT=$(py port)
start
mkdir -p "$A" "$TGT"
printf '%s\n' "$TGT" >"$A/backup-target"
umask 077
printf 'nextgen' >"$WORK/cred.user"
printf 'not-a-real-password' >"$WORK/cred.pass"
nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
rm -f "$WORK/cred.user" "$WORK/cred.pass"
umask 022
apply tenants root tenant:t1 tenant:t4
fake_up
apply t1 t1 vol:db vol:files wl:db:8081:db: wl:web:8080:files:db
end=$((SECONDS + 30))
for v in db files; do
	until nx any view volume "$v" --tenant t1 && has "on node fake-a"; do
		[ "$SECONDS" -ge "$end" ] && fail "volume $v is not fixed on fake-a within 30 s: $OUT"
		sleep 0.2
	done
done

# ======================================================================================
step "N.4a no target: refused, and nothing is ordered"
I=$(at)
nx 2 backup now db --tenant t1 --timeout 20s
need "error[P0526] a backup of t1/db cannot be taken now: there is no backup target"
need "error[P0526] a backup of t1/files cannot be taken now: there is no backup target"
N4A=$(say "$OUT" | grep -F "error[P0526]" | head -1)
sleep 2
noorders "$I" t1 "after the refusal"
say "$N4A"

step "N first backups: the target set, and t1's set backed up once"
apply target root target:https://backup.example.com/nextgen
settled 60 t1 db files
say "db: $(rec db t1 newest_at), files: $(rec files t1 newest_at)"

# ======================================================================================
step "N.1 backup now of one member: its set"
I=$(at)
nx 0 backup now db --tenant t1 --timeout 60s
say "$OUT"
need "asked for a backup now of t1/db, by owner at "
need "its backup set: t1/db, t1/files, on node fake-a, backed up together"
need "one time: "
DBB=$(field - '^t1\/db: backup \([^ ]*\) taken .*')
FB=$(field - '^t1\/files: backup \([^ ]*\) taken .*')
ONE=$(field - '^one time: \([^,]*\), for every volume$')
[ -n "$DBB" ] && [ -n "$FB" ] && [ -n "$ONE" ] || fail "the output does not give each identifier and one time: $OUT"
[ "$DBB" = "$(rec db t1 newest)" ] || fail "db's printed backup $DBB is not its record's newest, $(rec db t1 newest)"
[ "$FB" = "$(rec files t1 newest)" ] || fail "files's printed backup $FB is not its record's newest, $(rec files t1 newest)"
nx 0 decisions --from "$I" --tenant t1
DEC=$(say "$OUT" | py after "$I" | grep -E "controller:backups .* orders set run .*for a backup now asked by owner" | head -1)
[ -n "$DEC" ] || fail "no decision since the ask orders a set run for a backup now asked by owner: $(say "$OUT" | py after "$I" | grep ' orders ')"
say "$DEC" | cut -c1-240
say "PASS N.1 backup now of one member prints both volumes of its set, one time and each identifier; the decision that ordered the run names who asked (db and files, one time $ONE; decision ${DEC%% *}: \"... for a backup now asked by owner\")"

# ======================================================================================
step "N.2 asked while a run is in flight"
fake_down
I=$(at)
NS=$(wc -l <"$A/sets" | tr -d ' ')
bg "$WORK/n2a.out" db --tenant t1 --timeout 90s
P1=$BG
end=$((SECONDS + 30))
until [ "$(orders "$I" t1)" -ge 1 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the first ask ordered no run within 30 s: $(cat "$WORK/n2a.out")"
	sleep 0.2
done
bg "$WORK/n2b.out" db --tenant t1 --timeout 90s
P2=$BG
inlog 10 "$WORK/n2b.out" "asked for a backup now of t1/db"
sleep 2
N=$(orders "$I" t1)
[ "$N" = 1 ] || fail "$N runs ordered while the first was in flight, want 1"
fake_up
wait "$P1"
C1=$?
P1=""
wait "$P2"
C2=$?
P2=""
cat "$WORK/n2a.out" "$WORK/n2b.out"
[ "$C1" = 0 ] || fail "the first backup now exited $C1: $(cat "$WORK/n2a.out")"
[ "$C2" = 0 ] || fail "the second backup now exited $C2: $(cat "$WORK/n2b.out")"
N=$(orders "$I" t1)
[ "$N" = 2 ] || fail "$N runs ordered for the two asks, want 2: the first in flight, then a second"
# The node took two set runs since: R1, ordered with fake-a away for the first ask, and R2,
# ordered once R1 ended. A set's identifier is its run's, whose time is when it was ordered.
# The first ask may print either, since both were ordered after it; the second must print R2.
[ "$(wc -l <"$A/sets" | tr -d ' ')" = $((NS + 2)) ] || fail "fake-a took $(($(wc -l <"$A/sets") - NS)) set runs for the two asks, want 2: $(tail -3 "$A/sets")"
R1=$(sed -n "$((NS + 1))s/^set \([^ ]*\) .*/\1/p" "$A/sets")
R2=$(sed -n "$((NS + 2))s/^set \([^ ]*\) .*/\1/p" "$A/sets")
A2=$(field "$WORK/n2b.out" '^asked for a backup now of t1\/db, by owner at \([^ ]*\) (ask .*')
T2=$(field "$WORK/n2b.out" '^t1\/db: backup [^ ]* taken \([^ ]*\).*')
S2=$(field "$WORK/n2b.out" '^t1\/db: backup [^ ]* taken [^ ]* in set \([^ ]*\)$')
[ -n "$A2" ] && [ -n "$T2" ] || fail "the second ask's time or its backup's time is not printed"
py later "$(py idtime "$R1")" "$A2" || fail "run $R1 was ordered at $(py idtime "$R1"), not before the second ask at $A2: it was not in flight then"
py later "$A2" "$(py idtime "$R2")" || fail "run $R2 was ordered at $(py idtime "$R2"), not after the second ask at $A2"
[ "$S2" = "$R2" ] || fail "the second ask prints set $S2, not $R2, the run ordered after it"
py later "$A2" "$T2" || fail "the second ask's backup was taken at $T2, not after its ask at $A2"
grep -qF "one time: " "$WORK/n2b.out" || fail "the second ask does not print one time"
say "PASS N.2 asked while a run is in flight: a second run follows, and the time printed is after the ask (run ${R1: -8} ordered at $(py idtime "$R1") with fake-a away; the second ask at $A2; run ${R2: -8} ordered at $(py idtime "$R2"), once ${R1: -8} ended; two runs ordered in all; the second ask printed set ${R2: -8}, taken $T2)"

# The time a restore in N.3 goes back to: after N.2's backups.
sleep 1.1
TR=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sleep 1.1

# ======================================================================================
step "N.3 under a hold, and during a volume restore"
apply n3hold t1 wl:db:8081:db::recovering wl:web:8080:files:db:recovering
I=$(at)
# The order is checked first: it is the claim, and an ask that was taken waits 20 s for it.
nx any backup now db --tenant t1 --timeout 20s
N3OUT=$OUT N3CODE=$CODE
sleep 2
noorders "$I" t1 "under the hold"
OUT=$N3OUT
say "$OUT"
[ "$N3CODE" = 2 ] || fail "backup now under the hold exited $N3CODE, want 2: $OUT"
need "error[P0526] a backup of t1/db cannot be taken now: every workload that mounts it is held (db)"
need "error[P0526] a backup of t1/files cannot be taken now: every workload that mounts it is held (web)"
apply n3lift t1 wl:db:8081:db::none wl:web:8080:files:db:none
say "under the hold of db and web: refused, no run ordered; the hold lifted"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_RESTORE_EXIT=declared
export NEXTGEN_TEST_HOOKS NEXTGEN_TEST_RESTORE_EXIT
I=$(at)
nx 9 volume restore db files --tenant t1 --from "$TR" --timeout 60s
unset NEXTGEN_TEST_HOOKS NEXTGEN_TEST_RESTORE_EXIT
need "test hook: the command ends here, after declared, as if killed"
nx any backup now files --tenant t1 --timeout 20s
N3OUT=$OUT N3CODE=$CODE
sleep 2
noorders "$I" t1 "during the volume restore"
OUT=$N3OUT
say "$OUT"
[ "$N3CODE" = 2 ] || fail "backup now during the volume restore exited $N3CODE, want 2: $OUT"
need "error[P0526] a backup of t1/files cannot be taken now: every workload that mounts it is held (web)"
need "error[P0526] a backup of t1/db cannot be taken now: every workload that mounts it is held (db)"
N3R=$(say "$OUT" | grep -F "error[P0526] a backup of t1/files" | head -1)
nx 0 volume restore db files --tenant t1 --from "$TR" --timeout 60s
need "lifted at index "
settled 60 t1 db files
say "PASS N.3 under a hold, and during a volume restore: refused [backup-now] with the held workloads named, exit 2, and no run is ordered (under the hold: db's \"held (db)\", files's \"held (web)\"; stopped by the test hook after the volumes were declared again: \"$N3R\"; no run ordered in either, and the restore then finished)"

# ======================================================================================
step "N.4 backup off, and before a node has made the volume"
apply t4 t4 voloff:quiet wl:qw:8090:quiet:
I4=$(at)
nx 2 backup now quiet --tenant t4 --timeout 20s
need "error[P0526] a backup of t4/quiet cannot be taken now: its backup is off"
N4B=$(say "$OUT" | grep -F "error[P0526]" | head -1)
fake_down
apply t4late t4 vol:late wl:lw:8091:late:
nx 2 backup now late --tenant t4 --timeout 20s
need "error[P0526] a backup of t4/late cannot be taken now: no node has made it yet"
N4C=$(say "$OUT" | grep -F "error[P0526]" | head -1)
sleep 2
noorders "$I4" t4 "after the refusals"
fake_up
say "$N4A"
say "$N4B"
say "$N4C"
say "PASS N.4 with no target, with backup off, and before a node has made the volume: refused in words, and nothing is ordered (\"there is no backup target\", \"its backup is off\", \"no node has made it yet\"; no run ordered in t1 before the target, nor in t4)"

# ======================================================================================
step "N.5 a reader's credential"
settled 60 t4 late
settled 30 t1 db files
I=$(at)
nxr 2 backup now db --tenant t1 --timeout 20s
say "$OUT"
N5=$OUT
nxr 2 backup now --store --timeout 20s
[ -e "$D/backup.request" ] && fail "a reader's backup now --store wrote backup.request"
sleep 3
noorders "$I" t1 "after a reader's ask"
say "PASS N.5 a reader's credential is refused, and nothing is held (exit 2: \"$(say "$N5" | head -1 | cut -c1-120)\"; no run ordered in the 3 s after, where an ask held orders one at once; --store refused too, and no request written)"

# ======================================================================================
step "N.6 backup now --store, with a stand-in for the path unit and the store's backup unit"
UNIT=$ROOT/scripts/home-trial/nextgen-backup.service
PATHU=$ROOT/scripts/home-trial/nextgen-backup-request.path
grep -qx "PathExists=/var/lib/nextgen/server/backup.request" "$PATHU" || fail "the path unit does not watch /var/lib/nextgen/server/backup.request"
grep -qx "Unit=nextgen-backup.service" "$PATHU" || fail "the path unit does not start nextgen-backup.service"
COND=$(sed -n 's/^ExecCondition=//p' "$UNIT" | head -1 | sed "s#/var/lib/nextgen/server#$D#g")
case $COND in *"$D/backup.request"*) ;; *) fail "the store's backup unit's first ExecCondition does not take the request: $COND" ;; esac
printf 'ok\n' >"$WORK/store-answer"
(
	while :; do
		if [ -f "$D/backup.request" ]; then
			cat "$D/backup.request" >>"$WORK/requests" # one line, as the server writes it
			eval "$COND"
			[ -f "$D/backup.request" ] && { echo "the unit's first line left the request" >>"$WORK/requests"; exit 1; }
			sleep 0.5
			py last "$D/backup.last" "$(head -1 "$WORK/store-answer")"
		fi
		sleep 0.2
	done
) &
SPID=$!
nx 0 backup now --store --timeout 30s
say "$OUT"
need "asked for the store's own backup, by owner at "
grep -qF '"by":"owner"' "$WORK/requests" || fail "the stand-in saw no request by owner: $(cat "$WORK/requests" 2>/dev/null)"
SID=$(py get "$D/backup.last" id) STIME=$(py get "$D/backup.last" time)
need "the store's backup $SID is at the target, taken $STIME (backup.last)"
[ ! -e "$D/backup.request" ] || fail "the request is still beside the store"
printf 'failed:restic: the target refused the credential\n' >"$WORK/store-answer"
nx 1 backup now --store --timeout 30s
say "$OUT"
need "the store's backup failed at "
need ": restic: the target refused the credential (backup.last)"
[ "$(wc -l <"$WORK/requests" | tr -d ' ')" = 2 ] || fail "the stand-in took $(wc -l <"$WORK/requests") requests, want 2: $(cat "$WORK/requests")"
kill -TERM "$SPID" 2>/dev/null
wait "$SPID" 2>/dev/null
SPID=""
say "PASS N.6 backup now --store writes the request, and prints the time and identifier that backup.last then holds; a run that fails prints its line and exits 1 (backup ${SID:0:12}... taken $STIME; the request taken by the service's first line; the failed run's line printed, exit 1)"

# ======================================================================================
step "N.7 the control plane started again after the ask"
fake_down
I=$(at)
bg "$WORK/n7.out" db --tenant t1 --timeout 120s
P7=$BG
inlog 10 "$WORK/n7.out" "asked for a backup now of t1/db"
end=$((SECONDS + 30))
until [ "$(orders "$I" t1)" -ge 1 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the ask ordered no run within 30 s: $(cat "$WORK/n7.out")"
	sleep 0.2
done
stop
start
inlog 30 "$WORK/n7.out" "asking again"
fake_up
wait "$P7"
C7=$?
P7=""
cat "$WORK/n7.out"
[ "$C7" = 0 ] || fail "backup now exited $C7 after the restart: $(cat "$WORK/n7.out")"
grep -qF "the control plane no longer holds ask " "$WORK/n7.out" || fail "the command did not say the control plane no longer holds its ask"
[ "$(grep -c "^asked for a backup now of t1/db" "$WORK/n7.out")" = 2 ] || fail "the command did not ask twice"
T7=$(field "$WORK/n7.out" '^t1\/db: backup [^ ]* taken \([^ ]*\).*')
say "PASS N.7 the control plane restarted after the ask: the command asks again and ends 0 (asked, the server stopped and started on the same store, \"no longer holds ask ...: asking again\", db backed up $T7, exit 0)"

# ======================================================================================
step "N.8 one member's run fails: the one time is not said for every volume"
# The independent check's finding D1: with one member's run failed, the command printed that
# member's failure and then "one time: ..., for every volume".
settled 60 t1 db files
printf 'done\nvolume t1/db failed:the disk is full\n' >"$A/backup-script"
nx 1 backup now db --tenant t1 --timeout 60s
rm -f "$A/backup-script"
say "$OUT"
need "t1/db: the run failed: set run "
need ": the disk is full"
FB8=$(field - '^t1\/files: backup [^ ]* taken \([^ ]*\) in set .*')
[ -n "$FB8" ] || fail "files's backup and time are not printed: $OUT"
has "for every volume" && fail "the one time is said for every volume, with db's run failed: $OUT"
need "one time: $FB8, for t1/files only; t1/db has no backup of that time"
say "PASS N.8 one member's run fails: the command prints its line, and the one time only for the volumes that have a backup of it (\"one time: $FB8, for t1/files only; t1/db has no backup of that time\", exit 1)"

# ======================================================================================
step "N status"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"
say "PASS status reads undeclared_reads 0"
say "PASS group N"
PASSED=1
