#!/usr/bin/env bash
# backup-restore.sh: the control plane's half of a restore, and one writer, on fake nodes
# (plans/lose-the-machine.md, slice L6; the plan calls this script backup-fake.sh restore).
#
# Store A backs up a tenant's volumes to a fake target, a folder its fake node writes. A is
# stopped, as a machine lost. Store B, fresh, is started with A's root key and A's sealed
# secrets beside it to adopt, and applies A's saved declarations with apply --recover: each
# backed-up volume is made from its newest backup, and each workload but the database is held.
# B does not write into A's repositories until backup continue says it carries on from A; then
# A, started again, does not write into them either. Last, B's fake node, speaking protocol 13
# at most, is sent neither a volume to be made from a backup nor its instances (L6.11, added).
#
#   scripts/backup-restore.sh
#   NEXTGEN=/path/to/nextgen scripts/backup-restore.sh      # a prebuilt binary
#   BACKUP_PERIOD_S=5 scripts/backup-restore.sh             # the period, in whole seconds (3)
#
# Everything runs on this machine: two servers on loopback, each with a fake node, both fake
# nodes given the same folder as their target. No machine is used. PASS L6.6 (a raise on a
# real machine) is not shown here.
#
# It needs bash 3.2 and python3, prints each step's result, and on any failure prints the step
# and exits 1. The servers run with the test hooks; an undeclared read by a controller fails it.
#
# What it relies on from nextgen:
#   - the fake node's file DIR/backup-target, the target's folder: one JSON file for each
#     repository (root.home.pg-data.json), and TARGET/writes, one line for each backup written,
#     "REPOSITORY store STORE backup ID" (internal/fakenode/restore.go); and its file DIR/orders,
#     one line for each order (internal/fakenode/shapes10.go), "backup VOL run R store S
#     continues C repository URL key KEYID key_id ROOTKEYID" or "restore VOL run R backup B
#     repository URL key KEYID": the key itself is never written;
#   - `backup key check --secret-key F --tenant P --volume N`: "key ID", then "repository key ID
#     for volume N in tenant P";
#   - get volume_backup's fields made_from, made_from_at, made_from_store, newest, last_error;
#     R0308's facts store and newest; controller:backups's reasons "orders run R", "opens
#     error[R0308] ...", "R0308 ends";
#   - apply --recover's lines "recover: volume NAME: from_backup newest" and "recover: workload
#     NAME: hold recovering", and backup continue's plan line "it lets N volumes write: ...".
#   - fake run --protocol 10-13, the fake node's DIR/volumes/ID (the backup's identifier when
#     made from one, else empty) and DIR/instances.json; the server's line "node N: volume V,
#     to be made from backup B, is not sent to node N, ..." and node NAME's "not served" line;
#   - volume replace --empty keeps the volume's backup, backup_every and backup_keep, which get
#     --field prints as on, milliseconds and a number.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
P=${BACKUP_PERIOD_S:-3}
SLACK=2 # seconds a controller may be late on a shared machine
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/backup-restore.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
KEY=$WORK/root.key # the root key: A's, kept by hand, and given to B (the recovery key)
TGT=$WORK/target   # the fake target, the folder both fake nodes write
TARGET=https://backup.example.com/nextgen
T=root/home
SCRIPT="pg=listen:5432,app=listen:8080,notes=listen:8081,late=listen:8082"
STEP="" PASSED=0 OUT="" CODE=0
PID_a="" PID_b="" NPID_a="" NPID_b="" OWNER_a="" OWNER_b=""
D="" TOK="" TOKEN_owner=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a nested read of the store was reported: $NEXTGEN_READ_CHECK" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/nested-reads
cleanup() {
	local p
	for p in $NPID_a $NPID_b $PID_a $PID_b; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $NPID_a $NPID_b $PID_a $PID_b; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

# on a|b: the store the next commands go to.
on() {
	D=$WORK/$1 TOK=$WORK/tokens.$1
	eval "TOKEN_owner=\$OWNER_$1"
}
start() { # start a|b: the store's server, with the root key
	local i=0 pid
	on "$1"
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=${P}s "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$KEY" >>"$D.out" 2>>"$D.err" &
	pid=$!
	eval "PID_$1=$pid"
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$pid" 2>/dev/null || fail "server $1 exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server $1 not ready within 30 s: $(tail -3 "$D.err")"
		sleep 0.1
	done
}
fake_up() { # fake_up a|b: the store's fake node, fake-a or fake-b, with the shared target
	local f=$WORK/fake.$1
	mkdir -p "$f"
	printf '%s\n' "$TGT" >"$f/backup-target"
	NEXTGEN_TOKEN="$(cat "$WORK/token.node.$1")" "$BIN" fake run --server "http://$(cat "$WORK/$1/nextgen.addr")" --node "fake-$1" \
		--dir "$f" --script "$SCRIPT" >>"$WORK/fake.$1.log" 2>&1 &
	eval "NPID_$1=$!"
}
down() { # down a|b: the store's fake node and server stop, as a machine lost
	local p
	eval "p=\$NPID_$1"
	[ -n "$p" ] && { kill -TERM "$p" 2>/dev/null; wait "$p" 2>/dev/null; }
	eval "p=\$PID_$1"
	[ -n "$p" ] && { kill -TERM "$p" 2>/dev/null; wait "$p" 2>/dev/null; }
	eval "NPID_$1='' PID_$1=''"
}
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
as() { # as TOKEN WANT ARGS...: nx with another token
	local tok=$1 want=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
inlog() {
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2" 2>/dev/null)"
		sleep 0.2
	done
}
decs() { # decs ID FROM: the decisions about ID after index FROM (exclusive), one a line
	nx 0 decisions --from 1.0 --target "$1"
	say "$OUT" | py after "$2"
}
at() { local l; l=$(decs "$1" 0.0 | tail -1); say "${l%% *}" | grep -E "^[0-9]+\.[0-9]+$" || say 0.0; } # the newest decision about ID
waitdec() { # waitdec SECS ID FROM TEXT: until a decision about ID after FROM has TEXT; prints its line
	local end=$(($(date +%s) + $1)) l
	while :; do
		l=$(decs "$2" "$3" | grep -F -- "$4" | head -1)
		[ -n "$l" ] && { say "$l"; return 0; }
		[ "$(date +%s)" -ge "$end" ] && fail "no decision about $2 after $3 has \"$4\" within $1 s: $(decs "$2" "$3" | tail -4)"
		sleep 0.1
	done
}
field() { nx 0 get "$1" "$2" --tenant "$3" --field "$4"; say "$OUT"; }
fieldq() { nx any get "$1" "$2" --tenant "$3" --field "$4"; [ "$CODE" = 0 ] && say "$OUT"; } # empty when not there
vf() { nx any view workload "$1" --tenant $T --field "$2"; [ "$CODE" = 0 ] && say "$OUT"; }
waitf() { # waitf SECS WHAT COMMAND...: until COMMAND prints something other than "" or nothing
	local end=$((SECONDS + $1)) what=$2 got
	shift 2
	while :; do
		got=$("$@")
		[ -n "$got" ] && [ "$got" != '""' ] && { say "$got"; return 0; }
		[ "$SECONDS" -ge "$end" ] && fail "$what: nothing after $1 s"
		sleep 0.2
	done
}
diag() { # diag NAME TENANT CODE: the newest diagnosis of that name and code; sets DID, FACTS and DSTATE
	local id
	nx 0 list diagnosis --tenant "$2"
	DID=""
	for id in $(say "$OUT" | awk -v n="$1" '$1 == n { print $2 }' | sort -r); do
		nx 0 get --id "$id"
		[ "$(say "$OUT" | py getfield code)" = "$3" ] && { DID=$id; break; }
	done
	[ -n "$DID" ] || fail "no diagnosis $3 named $1 in $2"
	FACTS=$(say "$OUT" | py getfield facts)
	DSTATE=$(say "$OUT" | py getfield state)
}
writes() { grep -cF " store " "$TGT/writes" 2>/dev/null || true; } # backups written to the target
py() { python3 -I "$WORK/restore.py" "$@"; }

cat >"$WORK/restore.py" <<'PY'
import json, re, sys

cmd, args = sys.argv[1], sys.argv[2:]

def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}

def out(*changes):
    print(json.dumps({"changes": list(changes)}, indent=1))

def idx(s):
    a, b = s.split(".")
    return (int(a), int(b))

BUSY = "docker.io/library/busybox:1.37"
if cmd == "tenants":
    out(put("tenant", "home", {"description": "made by scripts/backup-restore.sh"}),
        put("tenant", "other", {"description": "made by scripts/backup-restore.sh"}))
elif cmd == "target":  # target ADDRESS
    out(put("backup_target", "default", {"address": args[0], "credential": "backup-target"}))
elif cmd == "home":  # the saved declarations of tenant home: a database and an app, each with a volume
    out(put("volume", "pg-data", {"class": "pinned", "size": "1Gi"}),
        put("volume", "app-files", {"class": "pinned", "size": "1Gi"}),
        put("workload", "pg", {"image": BUSY, "ports": [{"port": 5432}],
                               "mounts": [{"volume": "pg-data", "path": "/var/lib/postgresql/data"}]}),
        put("workload", "app", {"image": BUSY, "ports": [{"port": 8080}],
                                "mounts": [{"volume": "app-files", "path": "/data"}]}))
elif cmd == "volume":  # volume NAME FROM [REPLACEMENTS]: a volume made from backup FROM
    f = {"class": "pinned", "size": "1Gi", "from_backup": args[1]}
    if len(args) > 2:
        f["replacements"] = int(args[2])
    out(put("volume", args[0], f))
elif cmd == "notes":  # notes FROM: volume notes made from backup FROM, its backup declared, and a workload on it
    out(put("volume", "notes", {"class": "pinned", "size": "1Gi", "from_backup": args[0], "backup": "on", "backup_every": "2h", "backup_keep": 3}),
        put("workload", "notes", {"image": BUSY, "ports": [{"port": 8081}],
                                  "mounts": [{"volume": "notes", "path": "/notes"}]}))
elif cmd == "notes-cleared":  # volume notes as notes declares it, with no from_backup
    out(put("volume", "notes", {"class": "pinned", "size": "1Gi", "backup": "on", "backup_every": "2h", "backup_keep": 3}))
elif cmd == "late":  # volume late made from its newest backup, and a workload on it
    out(put("volume", "late", {"class": "pinned", "size": "1Gi", "from_backup": "newest"}),
        put("workload", "late", {"image": BUSY, "ports": [{"port": 8082}],
                                 "mounts": [{"volume": "late", "path": "/late"}]}))
elif cmd == "word":  # word NAME: in the line on stdin, the word after NAME
    w = sys.stdin.read().split()
    print(w[w.index(args[0]) + 1] if args[0] in w else "")
elif cmd == "newest":  # newest FILE: the newest backup in a fake repository: "ID TAKEN STORE"
    b = json.load(open(args[0]))[-1]
    print(b["id"], b["taken_at"], b["store"])
elif cmd == "count":  # count FILE: the backups in a fake repository
    try:
        print(len(json.load(open(args[0]))))
    except FileNotFoundError:
        print(0)
elif cmd == "after":  # after INDEX: the decision lines on stdin after INDEX
    for line in sys.stdin:
        f = line.split(" ", 1)
        if re.match(r"^\d+\.\d+$", f[0]) and idx(f[0]) > idx(args[0]):
            sys.stdout.write(line)
elif cmd == "getfield":  # getfield NAME: a field's value in get's output on stdin, unquoted
    for line in sys.stdin:
        m = re.match(r"^\s+\d+ (\S+)\s+(.*)$", line)
        if m and m.group(1) == args[0]:
            v = m.group(2).strip()
            print(json.loads(v) if v.startswith('"') else v)
            break
elif cmd == "fact":  # fact NAME: a field of the facts JSON on stdin
    print(json.loads(sys.stdin.read()).get(args[0], ""))
else:
    sys.exit("restore.py: unknown command " + cmd)
PY

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m), a period of $P s"
mkdir -p "$TGT"
umask 077
REPO_PG=$TGT/root.home.pg-data.json
py tenants >"$WORK/tenants.json"
py target "$TARGET" >"$WORK/target.json"
py home >"$WORK/home.json" # the saved declarations: A applies them, and B recovers from them

# ======================================================================================
step "0 Store A: tenant home's volumes backed up to the fake target"
OWNER_a=$("$BIN" token add --file "$WORK/tokens.a" --person owner --role admin | tail -1)
"$BIN" token add --file "$WORK/tokens.a" --node fake-a | tail -1 >"$WORK/token.node.a"
[ -n "$OWNER_a" ] && [ -s "$WORK/token.node.a" ] || fail "token add printed no token"
start a
nx 0 apply -f "$WORK/tenants.json" --tenant root
printf 'nextgen' >"$WORK/cred.user"
printf 'not-a-real-password' >"$WORK/cred.pass"
nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
rm -f "$WORK/cred.user" "$WORK/cred.pass"
nx 0 apply -f "$WORK/target.json" --tenant root
nx 0 apply -f "$WORK/home.json" --tenant $T
fake_up a
nx 0 get volume pg-data --tenant $T --field id
VID_a=$OUT
end=$((SECONDS + 4 * P + 30))
until [ "$(py count "$REPO_PG")" -ge 2 ] && [ "$(py count "$TGT/root.home.app-files.json")" -ge 1 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "store A wrote $(py count "$REPO_PG") backups of pg-data in $((4 * P + 30)) s: $(tail -3 "$WORK/fake.a.log")"
	sleep 0.2
done
say "  $(writes) backups at the fake target: $(tr '\n' ';' <"$TGT/writes")"

# ======================================================================================
step "L6.0 (added) A backup order carries the volume's repository key"
LINE=$(grep -F "backup home/pg-data run " "$WORK/fake.a/orders" | head -1)
[ -n "$LINE" ] || fail "the fake node noted no backup order of pg-data: $(head -3 "$WORK/fake.a/orders")"
SENT=$(say "$LINE" | py word key)
SENT_ROOT=$(say "$LINE" | py word key_id)
A_ID=$(say "$LINE" | py word store)
"$BIN" backup key check --secret-key "$KEY" --tenant $T --volume pg-data >"$WORK/keycheck" 2>&1 || fail "backup key check: $(cat "$WORK/keycheck")"
WANT=$(awk '$1 == "repository" { print $3 }' "$WORK/keycheck")
ROOTKEY=$(awk '$1 == "key" { print $2 }' "$WORK/keycheck")
case $SENT in none | malformed | "") fail "the order of pg-data carries no key that reads as one: $LINE" ;; esac
[ "$SENT" = "$WANT" ] || fail "the key sent with pg-data's order has identifier $SENT; backup key check derives $WANT"
[ "$SENT_ROOT" = "$ROOTKEY" ] || fail "the order names root key $SENT_ROOT; the root key is $ROOTKEY"
APPKEY=$(grep -F "backup home/app-files run " "$WORK/fake.a/orders" | head -1 | py word key)
[ -n "$APPKEY" ] && [ "$APPKEY" != "$SENT" ] || fail "app-files's order carries the same key as pg-data's, or none: $APPKEY"
say "  the fake node noted: ${LINE%% repository *} ... key $SENT key_id $SENT_ROOT"
say "PASS L6.0 (added) a backup order to a node at protocol 14 carries the volume's repository key and the root key's identifier: the identifier of the key the fake node was sent is the one backup key check derives for root/home pg-data ($SENT), app-files's key is another, and key_id is the root key's ($ROOTKEY); no key is printed"

# ======================================================================================
step "1 Store A is lost; store B starts fresh with the root key and A's sealed secrets"
down a
read -r NEWEST_ID NEWEST_AT NEWEST_STORE <<EOF
$(py newest "$REPO_PG")
EOF
[ "$NEWEST_STORE" = "$A_ID" ] || fail "the newest backup of pg-data is tagged $NEWEST_STORE, not store A $A_ID"
W0=$(writes)
mkdir -p "$WORK/b"
cp "$WORK/a/secrets.sealed" "$WORK/b/secrets.adopt" || fail "store A has no sealed secrets file"
OWNER_b=$("$BIN" token add --file "$WORK/tokens.b" --person owner --role admin | tail -1)
"$BIN" token add --file "$WORK/tokens.b" --node fake-b | tail -1 >"$WORK/token.node.b"
start b
nx 0 apply -f "$WORK/tenants.json" --tenant root
nx 0 secret adopt backup-target --tenant root
need "adopted"
nx 0 apply -f "$WORK/target.json" --tenant root
fake_up b
inlog 30 "$WORK/fake.b.log" "welcomed "
say "  store A ($A_ID) stopped; the newest backup of pg-data is ${NEWEST_ID:0:12}..., taken $NEWEST_AT; $W0 backups at the target"

# ======================================================================================
step "L6.1 apply --recover on the saved declarations"
SUM0=$(shasum -a 256 <"$WORK/home.json")
nx 0 apply --recover --run pg -f "$WORK/home.json" --tenant $T --no-wait
say "$OUT" | grep -E '^recover:|made from|held|starts on it|writes after' | sed 's/^/  /'
need "recover: volume pg-data: from_backup newest"
need "recover: volume app-files: from_backup newest"
need "recover: workload app: hold recovering"
need "recover: workload pg: starts, as --run names it"
[ "$(say "$OUT" | grep -c 'made from the newest backup the target lists then')" = 2 ] || fail "the plan does not say both volumes are made from a backup: $OUT"
need "writes after that backup are not in it"
need "held (recovering): instance app/0 is not placed until the hold is lifted"
need "starts on it: pg"
need "held, and started on it only when the hold is lifted: app"
[ "$(shasum -a 256 <"$WORK/home.json")" = "$SUM0" ] || fail "apply --recover changed the saved file"
grep -q from_backup "$WORK/home.json" && fail "the saved file names from_backup"
NODE_PG=$(waitf 30 "pg placed" vf pg instance.node)
[ "$NODE_PG" = fake-b ] || fail "pg is placed on $NODE_PG"
end=$((SECONDS + 30))
until [ "$(vf pg ready)" = ready ]; do
	[ "$SECONDS" -ge "$end" ] && fail "pg is not ready after 30 s: $(vf pg ready)"
	sleep 0.2
done
sleep 1
APP_NODE=$(vf app instance.node)
[ -z "$APP_NODE" ] || [ "$APP_NODE" = '""' ] || fail "app is placed, on $APP_NODE"
nx 0 view workload app --tenant $T
[ "$(vf app hold)" = recovering ] || fail "app is not held, recovering: $(vf app hold)"
PASS61="PASS L6.1 apply --recover: the plan names each volume made from a backup and each workload held; pg is placed, the app is not (pg ready on fake-b; app held, recovering, and not placed; the saved file's SHA-256 is unchanged)"
say "$PASS61"

# ======================================================================================
step "L6.2 The volume's row says which backup it was made from"
nx 0 get volume pg-data --tenant $T --field id
VID=$OUT
MADE=$(waitf $((P + 20)) "pg-data's made_from" fieldq volume_backup pg-data $T made_from)
MADE_AT=$(field volume_backup pg-data $T made_from_at)
MADE_BY=$(field volume_backup pg-data $T made_from_store)
[ "$MADE" = "$NEWEST_ID" ] || fail "made_from is $MADE; the newest backup at the target is $NEWEST_ID"
[ "$MADE_AT" = "$NEWEST_AT" ] || fail "made_from_at is $MADE_AT; that backup was taken $NEWEST_AT"
[ "$MADE_BY" = "$A_ID" ] || fail "made_from_store is $MADE_BY; store A is $A_ID"
grep -rqlF "$NEWEST_ID" "$WORK/fake.b/volumes" 2>/dev/null || grep -rqlF "$NEWEST_ID" "$WORK/fake.b" || fail "no file on fake-b holds backup $NEWEST_ID"
nx 0 view volume pg-data --tenant $T
need "made from backup $NEWEST_ID, taken $NEWEST_AT" "view volume pg-data"
nx 0 get volume_backup pg-data --tenant $T
say "$OUT" | grep -E ' made_from' | sed 's/^/  /'
say "PASS L6.2 the volume's row says which backup it was made from, when that was taken and which store wrote it (made_from ${MADE:0:12}..., made_from_at $MADE_AT, made_from_store $MADE_BY, store A's; the fake node's volume holds that backup)"

# ======================================================================================
step "L6.3 Before backup continue: B writes nothing into A's repositories"
OPEN=$(waitdec $((P + 20)) "$VID" 0.0 "opens error[R0308]")
say "  $OPEN"
diag pg-data $T R0308
[ "$DSTATE" = open ] || fail "R0308 is $DSTATE"
[ "$(say "$FACTS" | py fact store)" = "$A_ID" ] || fail "R0308 names store $(say "$FACTS" | py fact store), not A: $FACTS"
[ "$(say "$FACTS" | py fact newest)" = "$NEWEST_AT" ] || fail "R0308's newest is not that backup's time $NEWEST_AT: $FACTS"
nx 0 get --id "$DID"
say "  facts: $FACTS"
sleep $((2 * P + SLACK))
grep -F "backup " "$WORK/fake.b/orders" 2>/dev/null | grep -v '^restore' && fail "store B ordered a backup run: $(grep '^backup ' "$WORK/fake.b/orders")"
decs "$VID" 0.0 | grep -F ' orders run ' && fail "controller:backups ordered pg-data a run"
[ "$(writes)" = "$W0" ] || fail "the target saw $(($(writes) - W0)) writes: $(tail -2 "$TGT/writes")"
nx 0 explain volume pg-data --tenant $T
say "$OUT" | grep -F 'carry on' | head -1 | sed 's/^/  /'
PASS63="PASS L6.3 before backup continue: no run is ordered, [other-writer] is open on each restored volume, and the fake target saw no write (R0308 $DID names store A and its backup's time $NEWEST_AT; in $((2 * P + SLACK)) s no backup order reached fake-b and the target still holds $W0 backups)"
say "$PASS63"

# ======================================================================================
step "L6.5 Another tenant's token: no from_backup here, no backup continue"
OTHER=$("$BIN" token add --file "$WORK/tokens.b" --person mallory --role admin --tenant other | tail -1)
[ -n "$OTHER" ] || fail "token add mallory printed no token"
end=$((SECONDS + 20))
until as "$OTHER" any list workload --tenant other && [ "$CODE" = 0 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "mallory's token reads nothing of other after 20 s: $OUT"
	sleep 0.2
done
py volume app-files "$NEWEST_ID" >"$WORK/app-from.json"
nx 0 plan -f "$WORK/app-from.json" --tenant $T # the owner may: app-files is not made yet
nx 0 changesets --tenant $T
CS_HOME=$OUT
nx 0 changesets --tenant root
CS_ROOT=$OUT
nx 0 get volume app-files --tenant $T
V0=$OUT
nx 0 get backup_target default --tenant root
T0=$OUT
as "$OTHER" any apply -f "$WORK/app-from.json" --tenant $T
[ "$CODE" != 0 ] || fail "mallory's token set from_backup on home's volume app-files: $OUT"
say "  apply from_backup as other's admin: exit $CODE: $(say "$OUT" | head -1)"
as "$OTHER" any backup continue --store "$A_ID"
[ "$CODE" != 0 ] || fail "mallory's token ran backup continue: $OUT"
say "  backup continue as other's admin: exit $CODE: $(say "$OUT" | head -1)"
nx 0 changesets --tenant $T
[ "$OUT" = "$CS_HOME" ] || fail "a changeset was written in home: $OUT"
nx 0 changesets --tenant root
[ "$OUT" = "$CS_ROOT" ] || fail "a changeset was written in root: $OUT"
nx 0 get volume app-files --tenant $T
[ "$OUT" = "$V0" ] || fail "volume app-files changed: $OUT"
nx 0 get backup_target default --tenant root
[ "$OUT" = "$T0" ] || fail "the backup target changed: $OUT"
[ "$(writes)" = "$W0" ] || fail "the target saw a write"
PASS65="PASS L6.5 another tenant's token cannot set from_backup on this tenant's volume, and cannot run backup continue; nothing is written (both refused; no changeset in home or root, app-files and the target unchanged, the owner's plan of the same file is accepted)"
say "$PASS65"

# ======================================================================================
step "L6.4 backup continue: B carries on from A's backups"
nx 0 backup continue --store "$A_ID" --plan
say "$OUT" | grep -E 'carries on|lets' | sed 's/^/  /'
need "carries on from store $A_ID"
need "it lets 1 volumes write: root/home/pg-data (made from its backup taken $NEWEST_AT)"
nx 0 get backup_target default --tenant root --field continues
[ -z "$OUT" ] || [ "$OUT" = '""' ] || fail "backup continue --plan wrote continues: $OUT"
FROM=$(at "$VID")
nx 0 backup continue --store "$A_ID"
need "committed"
nx 0 get backup_target default --tenant root --field continues
[ "$OUT" = "$A_ID" ] || [ "$OUT" = "\"$A_ID\"" ] || fail "continues is $OUT"
GOOD=$(waitdec $((P + SLACK + 10)) "$VID" "$FROM" " made backup ")
CLOSE=$(waitdec $((P + SLACK + 10)) "$VID" "$FROM" "R0308 ends")
say "  $GOOD"
[ "$CLOSE" = "$GOOD" ] || say "  $CLOSE"
BLINE=$(grep -F "backup home/pg-data run " "$WORK/fake.b/orders" | head -1)
B_ID=$(say "$BLINE" | py word store)
[ "$(say "$BLINE" | py word continues)" = "$A_ID" ] || fail "B's order does not carry continues $A_ID: $BLINE"
[ -n "$B_ID" ] && [ "$B_ID" != "$A_ID" ] || fail "B's order names store $B_ID"
read -r NB_ID NB_AT NB_STORE <<EOF
$(py newest "$REPO_PG")
EOF
[ "$NB_STORE" = "$B_ID" ] || fail "the newest backup of pg-data is tagged $NB_STORE, not store B"
NEWEST_B=$(field volume_backup pg-data $T newest)
[ "$NEWEST_B" = "$NB_ID" ] || fail "B's newest is $NEWEST_B; the target's newest is $NB_ID"
diag pg-data $T R0308
[ "$DSTATE" != open ] || fail "R0308 is still open"
W1=$(writes)
PASS64="PASS L6.4 after backup continue: the next run is good and the diagnosis closes (the plan named home/pg-data; the run went to fake-b with continues naming A, backup ${NB_ID:0:12}... is tagged store B $B_ID; R0308 $DID $DSTATE)"
say "$PASS64"

# ======================================================================================
step "L6.3a (added) Store A comes back: the node's tag check sends nothing"
A_SEEN=$(grep -cF "root.home.pg-data store $A_ID" "$TGT/writes")
start a
fake_up a
FROM_A=$(at "$VID_a")
REFUSED=$(waitdec $((2 * P + SLACK + 20)) "$VID_a" "$FROM_A" "opens error[R0308]")
say "  $REFUSED"
diag pg-data $T R0308
[ "$(say "$FACTS" | py fact store)" = "$B_ID" ] || fail "A's R0308 names store $(say "$FACTS" | py fact store), not B $B_ID: $FACTS"
say "  facts: $FACTS"
decs "$VID_a" "$FROM_A" | grep -F 'failed' | head -1 | sed 's/^/  /'
sleep $((2 * P + SLACK))
[ "$(grep -cF "root.home.pg-data store $A_ID" "$TGT/writes")" = "$A_SEEN" ] || fail "store A wrote into pg-data's repository after B carried on: $(tail -3 "$TGT/writes")"
N=$(decs "$VID_a" "$FROM_A" | grep -cF ' orders run ')
[ "$N" -le 1 ] || fail "store A ordered $N runs of pg-data after the node refused one"
say "PASS L6.3a (added) the old store started again is ordered one run, its node finds the newest backup tagged by store B, sends nothing, and [other-writer] opens on A naming B; no further run is ordered (A's backups of pg-data at the target: still $A_SEEN)"
down a
on b

# ======================================================================================
step "L6.7 (added) from_backup the target lacks, volume replace --empty, and [made]"
py notes "$(printf 'ab%.0s' $(seq 32))" >"$WORK/notes.json"
nx 0 apply -f "$WORK/notes.json" --tenant $T
nx 0 get volume notes --tenant $T --field id
NID=$OUT
ERR=$(waitf $((P + 20)) "notes's last_error" fieldq volume_backup notes $T last_error)
case $ERR in *"holds no backup"*) ;; *) fail "notes's last_error: $ERR" ;; esac
[ "$(vf notes ready)" = ready ] && fail "notes is ready with no volume"
say "  last_error: $ERR"

# ---- L6.7a, inside L6.7: notes's restore has not finished (its backup is not at the target) --
step "L6.7a (added) with the restore not finished, a put that clears from_backup is refused [made] and nothing is written"
FROM_NOTES=$(field volume notes $T from_backup)
nx 0 get volume notes --tenant $T --field rev
REV_NOTES=$OUT
NODE_NOTES=$(waitf 20 "notes fixed on a node" vf notes instance.node)
py notes-cleared >"$WORK/notes-cleared.json"
nx 2 apply -f "$WORK/notes-cleared.json" --tenant $T
need "R0309" "the put that clears from_backup"
need "notes is fixed on node $NODE_NOTES and is being made there from backup" "the put that clears from_backup"
need "the restore has not finished, and from_backup cannot be cleared" "the put that clears from_backup"
lacks "already made" "the put that clears from_backup"
RL=$(say "$OUT" | grep -F R0309 | head -1)
nx 0 get volume notes --tenant $T --field rev
[ "$OUT" = "$REV_NOTES" ] || fail "notes's revision moved from $REV_NOTES to $OUT: the refused put was written"
[ "$(field volume notes $T from_backup)" = "$FROM_NOTES" ] || fail "notes's from_backup is no longer $FROM_NOTES"
# R0309's words for a volume fixed and not made, when from_backup is set again: not "already made".
py volume notes newest >"$WORK/notes-newest.json"
nx 2 apply -f "$WORK/notes-newest.json" --tenant $T
need "R0309" "the put that changes from_backup"
lacks "already made" "the put that changes from_backup"
say "  $RL"
say "PASS L6.7a (added) with the restore not finished, a put that clears from_backup is refused [made] and nothing is written (R0309 says notes is fixed on node $NODE_NOTES and being made there, not that it is made; notes's revision $REV_NOTES and from_backup unchanged; a put that sets it to newest is refused, and its words do not say made either)"
STEP="L6.7 (added) from_backup the target lacks, volume replace --empty, and [made]"
nx 0 volume replace notes --empty --tenant $T
nx 0 get volume notes --tenant $T --field from_backup
[ -z "$OUT" ] || [ "$OUT" = '""' ] || fail "replace --empty left from_backup $OUT"
KEPT=""; for f in backup backup_every backup_keep; do nx 0 get volume notes --tenant $T --field $f; KEPT="$KEPT $f=$OUT"; done; [ "$KEPT" = ' backup=on backup_every=7200000 backup_keep=3' ] || fail "replace --empty did not keep the volume's backup as declared (backup on, every 2h, keep 3):$KEPT"
end=$((SECONDS + 30))
until [ "$(vf notes ready)" = ready ]; do
	[ "$SECONDS" -ge "$end" ] && fail "notes is not ready, empty, 30 s after the replace: $(vf notes ready)"
	sleep 0.2
done
py volume notes newest 1 >"$WORK/notes-from.json"
nx 2 apply -f "$WORK/notes-from.json" --tenant $T
need "R0309"
say "  $(say "$OUT" | grep -F R0309 | head -1)"
say "PASS L6.7 (added) a volume ordered from a backup the target lacks is not made, and its workload does not start; volume replace --empty clears from_backup, keeps backup, backup_every and backup_keep, and it starts empty; from_backup on a volume its node made is refused [made]"

# ======================================================================================
step "L6.11 (added) A node below protocol 14 is sent no volume to be made from a backup"
# fake-b again, speaking protocol 13 at most: it takes no restore order, and would make a volume
# sent to it empty. Volume late names the newest backup in its repository (a copy of pg-data's
# at the fake target), and workload late mounts it.
kill -TERM "$NPID_b" 2>/dev/null; wait "$NPID_b" 2>/dev/null
cp "$REPO_PG" "$TGT/root.home.late.json"
LNEW=$(py newest "$TGT/root.home.late.json" | cut -d' ' -f1)
NEXTGEN_TOKEN="$(cat "$WORK/token.node.b")" "$BIN" fake run --server "http://$(cat "$WORK/b/nextgen.addr")" --node fake-b \
	--dir "$WORK/fake.b" --script "$SCRIPT" --protocol 10-13 >>"$WORK/fake.b13.log" 2>&1 &
NPID_b=$!
inlog 30 "$WORK/fake.b13.log" "welcomed "
py late >"$WORK/late.json"
nx 0 apply -f "$WORK/late.json" --tenant $T --no-wait
nx 0 get volume late --tenant $T --field id
LID=$OUT
NODE_L=$(waitf 30 "late placed" vf late instance.node)
[ "$NODE_L" = fake-b ] || fail "late is placed on $NODE_L"
LIID=$(vf late instance.id)
W13="volume home/late, to be made from backup newest, is not sent to node fake-b, nor the instances that attach it (late/0): its agent speaks protocol version 13, below 14, takes no restore order, and would make the volume empty; it is sent once the agent is upgraded"
inlog 20 "$D.out" "node fake-b: $W13"
nx 0 node fake-b
need "not served   volume home/late, to be made from backup newest, is not sent to node fake-b" "node fake-b"
NODEL=$(say "$OUT" | grep -F 'not served   volume home/late')
sleep 3
[ -e "$WORK/fake.b/volumes/$LID" ] && fail "fake-b at protocol 13 made volume late: \"$(cat "$WORK/fake.b/volumes/$LID")\" (empty when it holds nothing)"
grep -q "^restore home/late " "$WORK/fake.b/orders" 2>/dev/null && fail "fake-b at protocol 13 noted a restore order of late"
grep -qF "$LIID" "$WORK/fake.b/instances.json" 2>/dev/null && fail "fake-b at protocol 13 was sent late's instance $LIID"
[ "$(vf late ready)" = ready ] && fail "late is ready on a node at protocol 13"
say "  the server's log: node fake-b: ${W13:0:150}..."
say "  node fake-b:$(say "$NODEL" | cut -c1-120)..."
say "  3 s later: fake-b has no volume late ($LID) and was sent no instance of late; late is not ready"
# The agent upgraded: at 14 the volume goes with its restore order, and late starts on it.
kill -TERM "$NPID_b" 2>/dev/null; wait "$NPID_b" 2>/dev/null
fake_up b
inlog 30 "$WORK/fake.b/orders" "restore home/late run $LID backup newest"
end=$((SECONDS + 30))
until [ "$(vf late ready)" = ready ]; do
	[ "$SECONDS" -ge "$end" ] && fail "late is not ready 30 s after fake-b speaks protocol 14: $(vf late ready)"
	sleep 0.2
done
LB=$(cat "$WORK/fake.b/volumes/$LID" 2>/dev/null)
[ "$LB" = "$LNEW" ] || fail "at protocol 14 volume late holds \"$LB\", not the newest backup at its repository, $LNEW"
nx 0 node fake-b
lacks "volume home/late" "node fake-b"
say "  at protocol 14: the restore order of late reached fake-b, late was made from backup ${LB:0:12}... and is ready; node fake-b says nothing is withheld"
say "PASS L6.11 (added) a node below protocol 14 is sent neither a volume to be made from a backup nor the instances that attach it, and the server and node fake-b say why; at 14 the volume goes with its restore order and is made from the backup"

# ======================================================================================
step "L6.6 is not run here"
say "  L6.6 (a raise on a real machine: the fresh store adopts the volume, carries on its backups, and no backup is lost from the target) needs a real node and a real target: NOT RUN by this script"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || [ -z "$OUT" ] || fail "undeclared reads: $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read was reported: $(head -3 "$NEXTGEN_READ_CHECK")"
PASSED=1
say ""
say "PASS all steps"
