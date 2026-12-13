#!/usr/bin/env bash
# release-13.d/listed.sh, run by scripts/release-13.sh: group L, backups listed and restored as a
# set (plans/release-13.md, slice L). Each PASS line is the plan's, word for word, with what was
# seen in brackets after it.
#
#   scripts/release-13.sh L
#   NEXTGEN=/path/to/nextgen scripts/release-13.sh L     # a prebuilt binary; no vet, no build
#
# Everything runs on this computer: a server on loopback with a backup every few seconds
# (NEXTGEN_BACKUP_PERIOD, L_PERIOD_S, default 3), one fake node at protocol 17 that writes each
# backup to a fake target folder with the tags the real node gives restic (store=, key=,
# volume=, set=) and the one time of a set's run, and `backup list` from an install's folder of
# its own (--etc) with a stand-in restic that lists the fake target's backups of the repository
# it is handed. No machine is used, so no step skips. Tenant l holds volumes db, files and logs,
# and workloads pg (mounts db), app (mounts files) and lone (mounts logs). The steps:
#   - app calls nothing at first, so db and files are backed up alone; T0 is a time then;
#   - app then calls pg, and db and files are backed up as one set;
#   - pg is held, so files is backed up alone after that set (TA is its time), and a backup of db
#     that this store never recorded is written to the fake target, as a run that ended after a
#     hold, or a backup by hand, leaves one; pg is lifted, and the sets go on;
#   - L.1 to L.5. L.5 then runs scripts/one-application.sh R, whose R.4 and R.6 must pass.
#
# It needs bash 3.2 and python3, works in a fresh temporary directory kept on failure and removed
# on a pass, runs the server with the test hooks, and on any failure prints the step and exits 1.
# No token is on a command line.
#
# What it relies on from nextgen:
#   - `backup list --tenant T --etc DIR`: the lines by set, "  set SET, taken TIME: V ID, V ID"
#     and "  alone, taken TIME: V ID", with " (not recorded by this store: volume restore cannot
#     choose it)" after a backup's identifier when the store did not record it;
#   - `volume restore NAME... --from TIME|ID [--only] [--plan]`: "volume V: backup ID, taken T",
#     "one instant: every volume comes back from backup set SET, taken T", "NOT one instant: ...
#     gap between the volumes' backups: ...", "a newer backup of V, ID, taken T, is not of one
#     instant", "--only: ... so the two will be from different instants", and a refusal "backed
#     up in one backup set with V";
#   - `get volume_backup NAME --tenant T --field F`, `get volume NAME --field id`, `changesets`;
#   - the fake node's DIR/backup-target (a folder of REPOSITORY.json, each backup with its id,
#     taken_at, store, key_id and tags) and DIR/volumes/ID (the backup a volume was made from).
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ALL="L"
WANT=${*:-$ALL}
for g in $WANT; do
	case " $ALL " in *" $g "*) ;; *)
		echo "usage: scripts/release-13.sh [$ALL]...: no group $g" >&2
		exit 2
		;;
	esac
done
say() { printf '%s\n' "$*"; }

P=${L_PERIOD_S:-3}
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-13-listed.XXXXXX")
[ -n "$WORK" ] && [ -d "$WORK" ] || { say "FAIL L: no temporary folder could be made under $TMPROOT: set TMPDIR to a folder that exists" >&2; exit 1; }
BIN=${NEXTGEN:-$WORK/nextgen}
D=$WORK/main A=$WORK/fake-a TOK=$WORK/tokens TGT=$WORK/target ETC=$WORK/etc SB=$WORK/sbin
STEP="" PID="" APID="" LPID="" PASSED=0 OUT="" CODE=0 TOKEN_owner=""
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
	for p in $APID $PID $LPID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $APID $PID $LPID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
rec() { # rec VOLUME FIELD: the volume's record's field in tenant l, unquoted; empty when none
	nx any get volume_backup "$1" --tenant l --field "$2"
	[ "$CODE" = 0 ] && say "$OUT" | py unq
}
vid() { nx 0 get volume "$1" --tenant l --field id; say "$OUT"; }
changesets() { nx 0 changesets --tenant l; say "$OUT" | wc -l | tr -d ' '; }
hold() { nx 0 view workload "$1" --tenant l --field hold; say "$OUT"; }
doc() { local n=$1; shift; py doc "$@" >"$WORK/$n.json"; say "$WORK/$n.json"; }
apply() { nx 0 apply -f "$(doc "$1" "${@:3}")" --tenant "$2"; }
# waitset SECS: until db's and files' records name one set, newer than OLDSET, with one time;
# sets SET and SETAT.
waitset() {
	local end=$((SECONDS + $1)) a b x y
	while :; do
		a=$(rec db newest_set) b=$(rec files newest_set) x=$(rec db newest_at) y=$(rec files newest_at)
		if [ -n "$a" ] && [ "$a" = "$b" ] && [ "$a" != "${OLDSET:-}" ] && [ "$x" = "$y" ]; then
			SET=$a SETAT=$x
			return 0
		fi
		[ "$SECONDS" -ge "$end" ] && fail "db and files do not name one new set with one time within $1 s: db set \"$a\" at $x, files set \"$b\" at $y"
		sleep 0.2
	done
}
# waitalone SECS VOLUME: until the volume's newest is newer than OLDAT and names no set.
waitalone() {
	local end=$((SECONDS + $1)) s at
	while :; do
		s=$(rec "$2" newest_set) at=$(rec "$2" newest_at)
		[ -n "$at" ] && [ "$at" != "${OLDAT:-}" ] && [ -z "$s" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "volume $2 has no new backup alone within $1 s: set \"$s\" at $at"
		sleep 0.2
	done
}
py() { python3 -I "$WORK/listed.py" "$@"; }

cat >"$WORK/listed.py" <<'PY'
import datetime, json, os, re, sys

cmd, args = sys.argv[1], sys.argv[2:]
IMAGE = "docker.io/library/busybox:1.37"

def change(spec):
    # vol:NAME | wl:NAME:PORT:MOUNTS:CALLS[:HOLD] | tenant:NAME | target:ADDR
    f = spec.split(":")
    if f[0] == "vol":
        return {"op": "put", "kind": "volume", "name": f[1], "fields": {"class": "pinned", "size": "1Gi"}}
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
        return {"op": "put", "kind": "tenant", "name": f[1], "fields": {"description": "made by scripts/release-13.d/listed.sh"}}
    if f[0] == "target":
        return {"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": ":".join(f[1:]), "credential": "backup-target"}}
    sys.exit("listed.py: unknown change " + spec)

def ts(s):
    s = s.strip().strip('"')
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    m = re.match(r"^(.*T\d\d:\d\d:\d\d)(\.\d+)?(.*)$", s)
    frac = (m.group(2) or ".0")[:7]
    return datetime.datetime.fromisoformat(m.group(1) + frac + m.group(3)).timestamp()

if cmd == "doc":
    print(json.dumps({"changes": [change(a) for a in args]}))
elif cmd == "unq":
    v = sys.stdin.read().strip()
    print(json.loads(v) if v.startswith('"') else v)
elif cmd == "now":  # now: this instant, RFC 3339 in UTC to the microsecond
    print(datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"))
elif cmd == "insetid":  # insetid REPOFILE SET: the identifier of the backup tagged set=SET
    for b in json.load(open(args[0])):
        if "set=" + args[1] in (b.get("tags") or []):
            print(b["id"])
elif cmd == "inject":  # inject REPOFILE ID: a backup the store never recorded, tagged as the last
    p = args[0]
    bs = json.load(open(p))
    last = bs[-1]
    tags = [t for t in (last.get("tags") or []) if not t.startswith("set=")]
    bs.append({"id": args[1], "taken_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
               "store": last["store"], "key_id": last["key_id"], "tags": tags})
    with open(p + ".tmp", "w") as f:
        json.dump(bs, f)
    os.rename(p + ".tmp", p)
elif cmd == "atmost":  # atmost A B: A is at or before B
    sys.exit(0 if ts(args[0]) <= ts(args[1]) else 1)
elif cmd == "picks":  # picks: "NAME ID TIME" for each "volume NAME: backup ID, taken TIME;" on stdin
    for line in sys.stdin:
        m = re.match(r"^  volume (\S+): backup (\S+), taken (\S+);", line)
        if m:
            print(m.group(1), m.group(2), m.group(3))
elif cmd == "listen":  # listen PORTFILE: accepts and closes connections on a loopback port until killed
    import socket
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(64)
    with open(args[0] + ".tmp", "w") as f:
        f.write(str(s.getsockname()[1]))
    os.rename(args[0] + ".tmp", args[0])
    while True:
        c, _ = s.accept()
        c.close()
else:
    sys.exit("listed.py: unknown command " + cmd)
PY

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m), a test period of $P s"

# ======================================================================================
step "L setup: a server with backups every $P s, a fake node and a fake target, an install's folder for backup list"
mkdir -p "$D" "$A" "$TGT" "$ETC" "$SB"
chmod 700 "$ETC"
# The target's address is a loopback port that accepts connections: restic's wrapper opens one
# before it runs restic. The stand-in restic never dials it.
python3 -I "$WORK/listed.py" listen "$WORK/port" &
LPID=$!
i=0
until [ -s "$WORK/port" ]; do i=$((i + 1)); [ $i -gt 100 ] && fail "the loopback listener did not start"; sleep 0.1; done
ADDR=https://127.0.0.1:$(cat "$WORK/port")/cluster
printf '%s\n' "$TGT" >"$A/backup-target"
printf '%s\n' "$TGT" >"$SB/target"
# The stand-in restic: `version`, and `snapshots --json`, which lists the fake target's backups of
# the repository it is handed on fd 3 (named as the fake node names it) as restic lists them.
cat >"$SB/restic" <<'EOF'
#!/usr/bin/env bash
# A stand-in restic for scripts/release-13.d/listed.sh: it reads the fake target.
here=${0%/*}
case ${1:-} in
version) echo "restic 0.17.3 compiled with go1.23 on a stand-in" ;;
snapshots)
	loc=$(cat /dev/fd/3) && cat /dev/fd/4 >/dev/null
	python3 -I -c 'import json, os, re, sys
name = re.sub(r"[^a-z0-9.-]", "_", sys.argv[2].rstrip("/").rsplit("/", 1)[-1])
p = os.path.join(sys.argv[1], name + ".json")
bs = json.load(open(p)) if os.path.exists(p) else []
print(json.dumps([{"id": b["id"], "time": b["taken_at"], "hostname": "nextgen", "tags": b.get("tags") or []} for b in bs]))' "$(cat "$here/target")" "$loc"
	;;
*) echo "Fatal: the stand-in restic does only version and snapshots" >&2; exit 1 ;;
esac
EOF
chmod 755 "$SB/restic"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node fake-a | tail -1 >"$WORK/token.fake-a"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.fake-a" ] || fail "token add printed no token"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=${P}s "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready within 30 s: $(tail -3 "$D.err")"
	sleep 0.1
done
NEXTGEN_TOKEN="$(cat "$WORK/token.fake-a")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-a --dir "$A" >>"$A.log" 2>&1 &
APID=$!
umask 077
printf 'nextgen' >"$WORK/cred.user"
printf 'not-a-real-password' >"$WORK/cred.pass"
printf 'nextgen:not-a-real-password\n' >"$ETC/backup.cred"
printf 'NEXTGEN_SECRET_KEY=%s\n' "$D.secrets.key" >"$ETC/server.env"
printf 'NEXTGEN_RESTIC=%s\nNEXTGEN_BACKUP_CREDENTIAL=%s\n' "$SB/restic" "$ETC/backup.cred" >"$ETC/backup.env"
nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
rm -f "$WORK/cred.user" "$WORK/cred.pass"
umask 022
apply root root "target:$ADDR" tenant:l
# app calls nothing yet: db and files are backed up alone.
apply l1 l vol:db vol:files vol:logs wl:pg:5432:db: wl:app:8080:files: wl:lone:9000:logs:
OLDAT="" waitalone 60 db
OLDAT="" waitalone 60 files
OLDAT="" waitalone 60 logs
sleep 0.5
T0=$(py now)
say "db, files and logs each backed up alone; T0 is $T0"
sleep 0.5
apply l2 l vol:db vol:files vol:logs wl:pg:5432:db: wl:app:8080:files:pg wl:lone:9000:logs:
OLDSET="" waitset 60
say "app calls pg: db and files backed up in set $SET at $SETAT"
apply l3 l vol:db vol:files vol:logs wl:pg:5432:db::recovering wl:app:8080:files:pg wl:lone:9000:logs:
OLDAT=$(rec files newest_at) waitalone 60 files
TA=$(rec files newest_at) FA=$(rec files newest)
# db is held, so its record no longer moves: its newest is the last set before the hold.
S1=$(rec db newest_set) S1AT=$(rec db newest_at) DB1=$(rec db newest)
[ -n "$S1" ] || fail "db's newest backup names no set after the hold: $DB1 at $S1AT"
F1=$(py insetid "$TGT/root.l.files.json" "$S1")
[ -n "$F1" ] || fail "the fake target holds no backup of files tagged set=$S1: $(cat "$TGT/root.l.files.json")"
py atmost "$S1AT" "$TA" || fail "files' backup alone, at $TA, is not after the set's time $S1AT"
INJ=$(printf 'e%.0s' $(seq 64))
py inject "$TGT/root.l.db.json" "$INJ"
apply l4 l vol:db vol:files vol:logs wl:pg:5432:db::none wl:app:8080:files:pg wl:lone:9000:logs:
OLDSET=$S1 waitset 60
grep -qF "\"$INJ\"" "$TGT/root.l.db.json" || fail "the backup written to the fake target is gone from it"
say "pg held: files backed up alone, $FA at $TA; db's last set before it was $S1 at $S1AT (db $DB1, files $F1); a backup of db the store never recorded, $INJ, written to the fake target; pg lifted, and set $SET followed"

# ======================================================================================
step "L.1 backup list by set, and a backup this store did not record"
nx 0 backup list --tenant l --etc "$ETC"
say "$OUT"
need "backups of root/l by backup set, newest first"
LINE=$(say "$OUT" | grep -F "  set $S1, ")
[ -n "$LINE" ] || fail "no line for set $S1: $OUT"
case "$LINE" in *"taken $S1AT: "*) ;; *) fail "the line of set $S1 does not give its time $S1AT: $LINE" ;; esac
case "$LINE" in *"db $DB1"*"files $F1"*) ;; *) fail "the line of set $S1 does not give db $DB1 and files $F1: $LINE" ;; esac
case "$LINE" in *"not recorded"* | *"NOT one instant"*) fail "the line of set $S1 is marked: $LINE" ;; esac
say "$OUT" | grep -F "  alone, taken " | grep -qF "files $FA" || fail "no line alone for files' backup $FA: $OUT"
MARK=$(say "$OUT" | grep -F "db $INJ (not recorded by this store: volume restore cannot choose it)")
[ -n "$MARK" ] || fail "the backup the store did not record, $INJ, is not marked: $OUT"
NSETS=$(say "$OUT" | grep -c '^  set ')
NMARK=$(say "$OUT" | grep -c 'not recorded by this store')
[ "$NMARK" = 1 ] || fail "$NMARK backups are marked not recorded, want 1 ($INJ): $OUT"
CS0=$(changesets)
nx 2 volume restore db files --tenant l --from "$INJ" --plan
say "$OUT"
need "this store recorded no backup $INJ"
[ "$(changesets)" = "$CS0" ] || fail "the refused restore wrote a changeset"
say "PASS L.1 backup list prints one line for each set, with its time and each volume's identifier, and marks a backup this store did not record ($NSETS lines by set; set ${S1: -8}: db ${DB1:0:8} and files ${F1:0:8}, taken $S1AT; files' backup alone ${FA:0:8} on its own line; db's ${INJ:0:8}, written to the target and never recorded, marked, and volume restore --from it refused: \"this store recorded no backup\")"

# ======================================================================================
step "L.2 the plan for both volumes and a time names one set"
CS0=$(changesets)
nx 0 volume restore db files --tenant l --from "$TA" --plan
say "$OUT"
need "  volume db: backup $DB1, taken $S1AT;"
need "  volume files: backup $F1, taken $S1AT;"
need "  one instant: every volume comes back from backup set $S1, taken $S1AT"
need "a newer backup of files, $FA, taken $TA, is not of one instant with the other volumes' backups, and is not taken"
lacks "NOT one instant"
nx 0 volume restore db files --tenant l --from "$DB1" --plan
need "  volume files: backup $F1, taken $S1AT;" "the plan --from db's backup"
need "  one instant: every volume comes back from backup set $S1" "the plan --from db's backup"
[ "$(changesets)" = "$CS0" ] || fail "a plan wrote a changeset"
say "PASS L.2 volume restore --plan for both volumes and a time names one set and one time, and says one instant (to $TA, files' newer backup alone: set ${S1: -8} at $S1AT, and files' ${FA:0:8} named and not taken; --from db's ${DB1:0:8}: the same set, files ${F1:0:8})"

# ======================================================================================
step "L.3 one of the two named: refused; with --only, said"
CS0=$(changesets) VDB=$(vid db) VF=$(vid files)
nx 2 volume restore db --tenant l --from "$TA"
say "$OUT"
need "refused, and nothing was written"
need "volume db is backed up in one backup set with files"
need "give --only to restore db alone"
[ "$(changesets)" = "$CS0" ] || fail "the refused restore wrote a changeset"
[ "$(vid db)" = "$VDB" ] && [ "$(vid files)" = "$VF" ] || fail "the refused restore changed a volume"
[ "$(hold pg)" = none ] && [ "$(hold app)" = none ] || fail "the refused restore held a workload"
nx 0 volume restore db --only --tenant l --from "$TA" --plan
say "$OUT"
need "  volume db: backup $DB1, taken $S1AT;"
need "  --only: db restored alone; files, of the same backup set, stays as it is now, so the two will be from different instants"
[ "$(changesets)" = "$CS0" ] || fail "the plan with --only wrote a changeset"
say "PASS L.3 naming one of the two is refused with the other's name and nothing is written; with --only the plan says the two will be from different instants (exit 2, no changeset, no hold, both volumes as they were)"

# ======================================================================================
step "L.4 no set of both at or before the time"
nx 0 volume restore db files --tenant l --from "$T0" --plan
say "$OUT"
need "  NOT one instant: no backup set this store recorded holds a backup of each of db, files at or before the time"
need "gap between the volumes' backups: "
PICKS=$(say "$OUT" | py picks)
[ "$(say "$PICKS" | wc -l | tr -d ' ')" = 2 ] || fail "the plan names $(say "$PICKS" | wc -l | tr -d ' ') backups, want 2: $PICKS"
DBT=$(say "$PICKS" | awk '$1 == "db" { print $3 }') FT=$(say "$PICKS" | awk '$1 == "files" { print $3 }')
need "db taken $DBT, files taken $FT"
py atmost "$DBT" "$T0" && py atmost "$FT" "$T0" || fail "a backup chosen is after $T0: db $DBT, files $FT"
[ "$DBT" != "$FT" ] || fail "the two backups chosen have one time, $DBT"
GAP=$(say "$OUT" | sed -n 's/.*gap between the volumes.* backups: \([^,]*\),.*/\1/p')
say "PASS L.4 with no backup of both at one instant at or before the time, the plan says NOT one instant, with each time and the gap (to $T0, before app called pg: db $DBT, files $FT, gap $GAP)"

# ======================================================================================
step "L.5 the restore: both volumes made from the set chosen"
VDB0=$(vid db) VF0=$(vid files)
nx 0 volume restore db files --tenant l --from "$TA" --timeout 60s
say "$OUT"
need "one instant: every volume comes back from backup set $S1"
need "restored in root/l:"
VDB=$(vid db) VF=$(vid files)
[ "$VDB" != "$VDB0" ] && [ "$VF" != "$VF0" ] || fail "db or files kept its identity"
[ "$(cat "$A/volumes/$VDB")" = "$DB1" ] || fail "the fake node's db ($VDB) holds $(cat "$A/volumes/$VDB"), not backup $DB1 of set $S1"
[ "$(cat "$A/volumes/$VF")" = "$F1" ] || fail "the fake node's files ($VF) holds $(cat "$A/volumes/$VF"), not backup $F1 of set $S1"
[ "$(hold pg)" = none ] && [ "$(hold app)" = none ] || fail "pg or app is still held"
say "db made from $DB1 and files from $F1, both of set $S1; now scripts/one-application.sh R"
ROUT=$(NEXTGEN=$BIN bash "$ROOT/scripts/one-application.sh" R 2>&1)
RC=$?
say "$ROUT" | grep -E '^(PASS|FAIL|SKIP)'
[ "$RC" = 0 ] || fail "scripts/one-application.sh R exited $RC: $(say "$ROUT" | tail -5)"
say "$ROUT" | grep -q '^PASS R\.4 ' || fail "one-application.sh R printed no PASS R.4"
say "$ROUT" | grep -q '^PASS R\.6 ' || fail "one-application.sh R printed no PASS R.6"
say "PASS L.5 the restore: both volumes are made from the set chosen, and R.4 and R.6 of one-application.sh pass as before (db from ${DB1:0:8} and files from ${F1:0:8}, set ${S1: -8}, on the fake node; scripts/one-application.sh R: PASS R.4 and PASS R.6)"

# ======================================================================================
step "L status"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"
say "PASS group L"
PASSED=1
