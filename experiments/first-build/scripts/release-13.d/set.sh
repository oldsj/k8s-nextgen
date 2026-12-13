#!/usr/bin/env bash
# release-13.d/set.sh, run by scripts/release-13.sh: group T, a backup set, the control plane's
# half (plans/release-13.md, slice T1). Each PASS line is the plan's, word for word, with what
# was seen in brackets after it.
#
#   scripts/release-13.sh T
#   NEXTGEN=/path/to/nextgen scripts/release-13.sh T     # a prebuilt binary; no vet, no build
#
# Everything runs on this computer: a server on loopback and two fake nodes, fake-a and fake-b
# (`nextgen fake run`). No machine is used, so no step skips. The count of invocations (M) runs
# first, on the server without the test period, where a volume's own backup_every holds; the
# server is then started again on the same store with NEXTGEN_BACKUP_PERIOD at P seconds for
# T.1, T.2 and T.4 to T.8, and once more without it for T.3, T.9 and T.10. T.6 leaves fake-a
# stopped, so that T.7's first volumes are fixed on fake-b. M's volumes stay, and are backed up
# every P seconds too: the checks of group T read tenant t1's lines and t7's. T.9 reads plans
# only. T.10 stops fake-a, then the server, starts the server again, asks for a backup now at
# once, and starts fake-a only once a run of t3's set has fallen due.
#
# It needs bash 3.2 and python3, works in a fresh temporary directory kept on failure and removed
# on a pass, runs the server with the test hooks (an undeclared read by a controller fails it),
# and on any failure prints the step and exits 1. No token is on a command line.
#
# What it relies on from nextgen:
#   - `plan -f FILE --tenant T` printing each derived line under its object;
#   - `get volume_backup NAME --tenant T --field F` (a string quoted), `get KIND NAME --field id`,
#     `decisions --from 1.0 --target ID` ("INDEX controller:NAME ... REASON [ROWS]"),
#     `history --id ID`, `view volume NAME --tenant T`, `status --field F` with
#     invoked_backups and undeclared_reads;
#   - controller:backups's reasons "orders set run R on node N, of volumes A, B", "orders run R",
#     "run R made backup B in set S", "run R failed: LINE", and the server's line "decision
#     refused, read again later: ... the object ID is at rev";
#   - the fake node's DIR/backup-script (a first line, and "volume NAME ANSWER" for one volume),
#     DIR/orders and DIR/sets ("set S run R taken T volumes A B"), and --protocol 10-16;
#   - the first node by name is placed first, and a pinned volume stays on its node;
#   - `backup now`'s lines "asked for a backup now of T/NAME, by PERSON at TIME ..." and "one
#     time: TIME, for every volume", and `explain volume` printing controller:backups's wait.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ALL="T"
WANT=${*:-$ALL}
for g in $WANT; do
	case " $ALL " in *" $g "*) ;; *)
		echo "usage: scripts/release-13.sh [$ALL]...: no group $g" >&2
		exit 2
		;;
	esac
done
say() { printf '%s\n' "$*"; }

P=${SET_PERIOD_S:-3}
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-13-set.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
D=$WORK/main A=$WORK/fake-a B=$WORK/fake-b TOK=$WORK/tokens
STEP="" PID="" APID="" BPID="" QPID="" PASSED=0 OUT="" CODE=0 TOKEN_owner=""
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
	for p in $QPID $BPID $APID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $QPID $BPID $APID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

start() { # start [PERIOD]: the server, with the test period when given
	local i=0
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	if [ -n "${1:-}" ]; then
		NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=$1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	else
		NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	fi
	PID=$!
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s: $(tail -3 "$D.err")"
		sleep 0.1
	done
}
stop() { kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
fake_up() { # fake_up a|b [PROTOCOL]
	local dir=$A node=fake-a extra=""
	[ "$1" = b ] && dir=$B node=fake-b
	[ -n "${2:-}" ] && extra="--protocol $2"
	mkdir -p "$dir"
	touch "$dir.log"
	local n end=$((SECONDS + 30))
	n=$(grep -c "welcomed " "$dir.log")
	# shellcheck disable=SC2086 # extra is empty or two words
	NEXTGEN_TOKEN="$(cat "$WORK/token.$node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$node" --dir "$dir" $extra >>"$dir.log" 2>&1 &
	if [ "$1" = b ]; then BPID=$!; else APID=$!; fi
	until [ "$(grep -c "welcomed " "$dir.log")" -gt "$n" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "$node was not welcomed within 30 s: $(tail -3 "$dir.log")"
		sleep 0.2
	done
}
fake_down() { # fake_down a|b
	local p=$APID
	[ "$1" = b ] && p=$BPID
	kill -TERM "$p" 2>/dev/null
	wait "$p" 2>/dev/null
	if [ "$1" = b ]; then BPID=""; else APID=""; fi
}
inlog() { # inlog SECS FILE TEXT: until TEXT is in FILE, after the line count when the call began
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
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
rec() { # rec VOLUME TENANT FIELD: the volume's record's field, unquoted; empty when there is none
	nx any get volume_backup "$1" --tenant "$2" --field "$3"
	[ "$CODE" = 0 ] && say "$OUT" | py unq
}
onnode() { nx any view volume "$1" --tenant "$2"; has "on node $3"; } # onnode VOLUME TENANT NODE
vid() { nx 0 get "$1" "$2" --tenant "$3" --field id; say "$OUT"; }
decs() { nx 0 decisions --from 1.0 --target "$1"; say "$OUT"; }
# doc NAME CHANGE...: writes a changeset of the changes to $WORK/NAME.json and prints its path.
doc() { local n=$1; shift; py doc "$@" >"$WORK/$n.json"; say "$WORK/$n.json"; }
apply() { nx 0 apply -f "$(doc "$1" "${@:3}")" --tenant "$2"; }
plan() { nx any plan -f "$(doc "$1" "${@:3}")" --tenant "$2"; }
# waitset SECS TENANT VOLUME...: until every volume's record names one set, the same, newer
# than the one in OLDSET, with one time; sets SET and SETAT.
waitset() {
	local secs=$1 end=$((SECONDS + $1)) t=$2 s at ok v
	shift 2
	while :; do
		ok=1 s="" at=""
		for v in "$@"; do
			local vs va
			vs=$(rec "$v" "$t" newest_set) va=$(rec "$v" "$t" newest_at)
			if [ -z "$vs" ] || [ "$vs" = "${OLDSET:-}" ] || { [ -n "$s" ] && [ "$vs" != "$s" ]; } || { [ -n "$at" ] && [ "$va" != "$at" ]; }; then
				ok=0
				break
			fi
			s=$vs at=$va
		done
		[ "$ok" = 1 ] && { SET=$s SETAT=$at; return 0; }
		[ "$SECONDS" -ge "$end" ] && fail "the records of $* in $t do not name one new set with one time within $secs s: $(for v in "$@"; do say "$v: set $(rec "$v" "$t" newest_set) at $(rec "$v" "$t" newest_at) failures $(rec "$v" "$t" failures)"; done)"
		sleep 0.2
	done
}
# waitalone SECS TENANT VOLUME: until the record's newest is newer than OLDAT and names no set.
waitalone() {
	local end=$((SECONDS + $1)) s at
	while :; do
		s=$(rec "$3" "$2" newest_set) at=$(rec "$3" "$2" newest_at)
		[ -n "$at" ] && [ "$at" != "${OLDAT:-}" ] && [ -z "$s" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "volume $3 in $2 has no new backup alone within $1 s: set \"$s\" at $at"
		sleep 0.2
	done
}
py() { python3 -I "$WORK/set.py" "$@"; }

cat >"$WORK/set.py" <<'PY'
import datetime, json, re, sys

cmd, args = sys.argv[1], sys.argv[2:]
IMAGE = "docker.io/library/busybox:1.37"

def change(spec):
    # vol:NAME[:EVERY[:off]] | wl:NAME:PORT:MOUNTS:CALLS[:HOLD] | tenant:NAME | target:ADDR | del:KIND:NAME
    f = spec.split(":")
    if f[0] == "vol":
        fields = {"class": "pinned", "size": "1Gi"}
        if len(f) > 2 and f[2]:
            fields["backup_every"] = f[2]
        if len(f) > 3 and f[3] == "off":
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
    if f[0] == "env":  # env:NAME:PORT:VALUE[:CALLS]: a workload that mounts nothing, with one variable
        fields = {"image": IMAGE, "ports": [{"port": int(f[2])}], "env": {"V": f[3]}}
        if len(f) > 4 and f[4]:
            fields["calls"] = f[4].split(",")
        return {"op": "put", "kind": "workload", "name": f[1], "fields": fields}
    if f[0] == "tenant":
        return {"op": "put", "kind": "tenant", "name": f[1], "fields": {"description": "made by scripts/release-13.d/set.sh"}}
    if f[0] == "target":
        return {"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": ":".join(f[1:]), "credential": "backup-target"}}
    if f[0] == "del":
        return {"op": "delete", "kind": f[1], "name": f[2]}
    sys.exit("set.py: unknown change " + spec)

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
elif cmd == "dueis":  # dueis NEWEST_AT DUE_MS SECONDS: due_ms is newest_at plus SECONDS, to the ms
    want = int(ts(args[0]) * 1000 + float(args[2]) * 1000)
    sys.exit(0 if abs(int(args[1]) - want) <= 1 else 1)
elif cmd == "after":  # after INDEX: the decision lines on stdin after INDEX
    for line in sys.stdin:
        f = line.split(" ", 1)
        if re.match(r"^\d+\.\d+$", f[0]) and idx(f[0]) > idx(args[0]):
            sys.stdout.write(line)
elif cmd == "last":  # last: the greatest index of the decision lines on stdin
    last = "0.0"
    for line in sys.stdin:
        f = line.split(" ", 1)
        if re.match(r"^\d+\.\d+$", f[0]) and idx(f[0]) > idx(last):
            last = f[0]
    print(last)
elif cmd == "underhold":  # underhold HISTORY VOLUME: set orders on stdin that back up VOLUME while its workload was held
    revs, cur = [], None
    for line in open(args[0]):
        m = re.match(r"^rev \S+ at index (\d+\.\d+) by \S+, (\S+)", line)
        if m:
            cur = {"idx": idx(m.group(1)), "hold": "none"}
            revs.append(cur)
        m = re.match(r'^\s+hold = "?(\w+)"?', line)
        if m and cur:
            cur["hold"] = m.group(1)
    holds = sum(1 for i in range(1, len(revs)) if revs[i]["hold"] != "none" and revs[i - 1]["hold"] == "none")
    orders, bad = 0, []
    for line in sys.stdin:
        f = line.split(" ", 1)
        m = re.search(r" orders set run \S+ on node \S+, of volumes ([^;\[]*)", line)
        if not re.match(r"^\d+\.\d+$", f[0]) or not m:
            continue
        if args[1] not in [v.strip() for v in m.group(1).split(",")]:
            continue
        orders += 1
        before = [r for r in revs if r["idx"] < idx(f[0])]
        if before and before[-1]["hold"] != "none":
            bad.append(line.strip()[:200])
    print(holds, orders, len(bad))
    for b in bad:
        print(b)
elif cmd == "under":  # under HEADER TEXT: TEXT is in a line printed under the plan's object whose line begins HEADER
    cur, found = "", False
    for line in sys.stdin:
        if not line.startswith(" "):
            cur = line
        elif cur.startswith(args[0]) and args[1] in line:
            found = True
    sys.exit(0 if found else 1)
elif cmd == "until":  # until T OFF-MS PERIOD-S: sleeps until OFF-MS before T plus the period
    import time
    d = ts(args[0]) + float(args[2]) - float(args[1]) / 1000 - time.time()
    if d > 0:
        time.sleep(d)
elif cmd == "left":  # left T PERIOD-S: whole seconds from now until T plus the period, at least 0
    import time
    print(max(0, int(ts(args[0]) + float(args[1]) - time.time())))
else:
    sys.exit("set.py: unknown command " + cmd)
PY

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m), a test period of $P s"

# ======================================================================================
step "T setup: a server without the test period, the backup target, fake-a"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node fake-a | tail -1 >"$WORK/token.fake-a"
"$BIN" token add --file "$TOK" --node fake-b | tail -1 >"$WORK/token.fake-b"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.fake-a" ] && [ -s "$WORK/token.fake-b" ] || fail "token add printed no token"
start
umask 077
printf 'nextgen' >"$WORK/cred.user"
printf 'not-a-real-password' >"$WORK/cred.pass"
nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
rm -f "$WORK/cred.user" "$WORK/cred.pass"
umask 022
apply target root target:https://backup.example.com/nextgen
apply tenants root tenant:t1 tenant:t3 tenant:m1 tenant:m2 tenant:m3 tenant:t7
fake_up a

# ======================================================================================
step "M one unrelated workload change: how many invocations of controller:backups"
# Ten volumes in three tenants, m1's four, m2's three and m3's three, each mounted by a workload,
# at the default period, so no run comes due while the figure is read.
apply m1 m1 vol:m1a vol:m1b vol:m1c vol:m1d wl:m1w:8080:m1a,m1b,m1c,m1d: env:m1q:8081:one
apply m2 m2 vol:m2a vol:m2b vol:m2c wl:m2w:8080:m2a,m2b,m2c:
apply m3 m3 vol:m3a vol:m3b vol:m3c wl:m3w:8080:m3a,m3b,m3c:
end=$((SECONDS + 60))
for t_v in m1/m1a m1/m1b m1/m1c m1/m1d m2/m2a m2/m2b m2/m2c m3/m3a m3/m3b m3/m3c; do
	until [ -n "$(rec "${t_v#*/}" "${t_v%/*}" newest)" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "volume $t_v has no first backup within 60 s"
		sleep 0.2
	done
done
settle() { # until invoked_backups stays the same for 3 s; prints it
	local a b
	nx 0 status --field invoked_backups
	a=$OUT
	while :; do
		sleep 3
		nx 0 status --field invoked_backups
		b=$OUT
		[ "$a" = "$b" ] && { say "$b"; return 0; }
		a=$b
	done
}
I0=$(settle)
apply m1q m1 env:m1q:8081:two
I1=$(settle)
apply m1q2 m1 env:m1q:8081:two:m1w
I2=$(settle)
say "M: with ten volumes in three tenants, a change of one workload's env (no field controller:backups reads) cost $((I1 - I0)) invocations of controller:backups; a change of its calls (a field it reads by the path all) cost $((I2 - I1))"
M_LINE="a change of one workload's env $((I1 - I0)), of its calls $((I2 - I1))"

# ======================================================================================
step "T restart: the same store with the test period of $P s"
fake_down a
stop
start "${P}s"
fake_up a

# ======================================================================================
step "T.1 two volumes whose workloads are joined by a call: one set run"
SET1="vol:files vol:db wl:web:8080:files:db wl:db:8081:db:"
plan t1plan t1 $SET1
say "$OUT" >"$WORK/t1-plan.txt"
need "backed up together with db, as one set" "the plan of t1"
need "backed up together with files, as one set" "the plan of t1"
apply t1 t1 $SET1
FID=$(vid volume files t1) DBID=$(vid volume db t1)
OLDSET="" waitset 60 t1 files db
grep -qF "set $SET run $SET " "$A/sets" || fail "fake-a noted no set $SET: $(cat "$A/sets" 2>/dev/null)"
L=$(grep -F "set $SET run $SET " "$A/sets")
case "$L" in *" volumes "*files*) ;; *) fail "set $SET backed up more or less than files and db: $L" ;; esac
case "$L" in *" volumes "*db*) ;; *) fail "set $SET backed up more or less than files and db: $L" ;; esac
ORD=$( { decs "$FID"; decs "$DBID"; } | grep -cF " orders set run ${SET: -8} ")
[ "$ORD" = 1 ] || fail "$ORD decisions order set run $SET, want 1"
TAKEN=$( { decs "$FID"; decs "$DBID"; } | grep -cF "run ${SET: -8} made backup ")
[ "$TAKEN" = 2 ] || fail "$TAKEN decisions take a backup of run $SET, want 2"
say "fake-a: $L"
say "PASS T.1 two volumes whose workloads are joined by a call: one decision orders one run; the node is sent both orders with one set identifier; both records name that set and one time; the plan of the declaration said they are backed up together (set ${SET: -8}, taken $SETAT; one decision orders it, two take it; the plan under each volume: \"backed up together with ..., as one set\")"

# ======================================================================================
step "T.2 a volume no call joins is backed up alone"
apply t2 t1 vol:logs wl:logger:8082:logs:
LID=$(vid volume logs t1)
OLDAT="" waitalone 30 t1 logs
decs "$LID" | grep -qF " orders run " || fail "no decision orders a run of logs alone"
decs "$LID" | grep -qF " orders set run " && fail "a set run is ordered by logs"
grep -F "volumes" "$A/sets" | grep -qE "/logs( |$)" && fail "fake-a backed up logs in a set: $(grep -F logs "$A/sets")"
say "PASS T.2 a volume whose workload no call joins is ordered alone at its own period, and its record names no set (logs: newest_set empty, ordered by \"orders run\", in no line of fake-a's sets)"

# ======================================================================================
step "T.4 held members"
apply t4 t1 vol:cache wl:cache:8083:cache: wl:web:8080:files:db,cache
CID=$(vid volume cache t1)
OLDSET=$SET waitset 60 t1 files db cache
say "files, db and cache backed up in set ${SET: -8}"
apply t4hold t1 wl:cache:8083:cache::recovering
OLDSET=$SET waitset 60 t1 files db
grep -F "set $SET run" "$A/sets" | grep -qE "/cache( |$)" && fail "set $SET backed up cache while it was held: $(grep -F "set $SET" "$A/sets")"
say "cache held: files and db backed up in set ${SET: -8} without it"
apply t4all t1 wl:cache:8083:cache::recovering wl:web:8080:files:db,cache:recovering wl:db:8081:db::recovering
sleep 1
N0=$(grep -c " t1/" "$A/sets")
IX=$( { decs "$FID"; decs "$DBID"; decs "$CID"; } | py last)
sleep $((2 * P + 1))
N1=$(grep -c " t1/" "$A/sets")
[ "$N0" = "$N1" ] || fail "fake-a began a set run with every member held: $(tail -1 "$A/sets")"
for id in $FID $DBID $CID; do
	decs "$id" | py after "$IX" | grep -F " orders " && fail "a run was ordered with every member held"
done
say "every member held: no order in $((2 * P + 1)) s"
# A hold committed after the read: cache's hold set just before the set's next run is due, at
# least ten times and until one set order is refused for it, forty at most. An order read
# before the hold would commit after it unless refused.
apply t4lift t1 wl:cache:8083:cache::none wl:web:8080:files:db,cache:none wl:db:8081:db::none
CWID=$(vid workload cache t1)
AIMED=0
refused() { grep -F 'controller:backups: decision refused' "$D.out" | grep -F "the object $CWID is at rev" | grep -cF ' orders set run '; }
for off in 120 80 40 0 100 60 20 140 90 50 10 110 70 30 160 130 25 75 5 150 \
	115 85 45 15 105 65 35 145 95 55 155 125 0 60 30 90 10 50 70 20; do
	OLDSET=$SET waitset $((P + 15)) t1 files db cache
	py until "$SETAT" "$off" "$P"
	apply t4aim t1 wl:cache:8083:cache::recovering
	AIMED=$((AIMED + 1))
	sleep 0.5
	apply t4lift t1 wl:cache:8083:cache::none
	[ "$AIMED" -ge 10 ] && [ "$(refused)" -ge 1 ] && break
done
nx 0 history --id "$CWID"
say "$OUT" >"$WORK/cache-history.txt"
{ decs "$FID"; decs "$DBID"; decs "$CID"; } >"$WORK/t1-decs.txt"
py underhold "$WORK/cache-history.txt" cache <"$WORK/t1-decs.txt" >"$WORK/t4-check.txt"
read -r HOLDS ORDERS BAD <"$WORK/t4-check.txt"
[ "$BAD" = 0 ] || fail "$BAD set orders back up cache while its workload was held: $(tail -n +2 "$WORK/t4-check.txt" | head -3)"
REFUSED=$(refused)
[ "$REFUSED" -ge 1 ] || fail "no set order was refused for cache's hold in $AIMED aimed holds (the aim missed every time; run again)"
say "$AIMED holds of cache aimed at the set's due time: $REFUSED set orders refused for cache's new revision; $ORDERS set orders back up cache, none while it was held"
say "PASS T.4 a member whose every mounting workload is held is left out and the rest are still one set; with every member held nothing is ordered; a hold committed after the read refuses the order (cache held: files and db in one set without it; all three held: no order in $((2 * P + 1)) s; $REFUSED of the set's orders refused at commit for cache's hold, in $AIMED aimed holds)"

# ======================================================================================
step "T.5 the call removed, then declared again"
plan t5plan t1 wl:web:8080:files:cache
say "$OUT" >"$WORK/t5-plan.txt"
need "volumes cache, db and files are no longer backed up together" "the plan of the removed call"
need "db alone" "the plan of the removed call"
apply t5 t1 wl:web:8080:files:cache
OLDAT=$(rec db t1 newest_at) waitalone $((3 * P + 15)) t1 db
OLDSET=$SET waitset $((3 * P + 15)) t1 files cache
L=$(grep -F "set $SET run" "$A/sets")
case "$L" in *"/db"*) fail "set $SET backed up db after the call was removed: $L" ;; esac
say "after the removal: db alone, files and cache in set ${SET: -8}"
plan t5again t1 wl:web:8080:files:db,cache
need "volumes cache, db and files are now backed up together" "the plan of the call declared again"
apply t5again t1 wl:web:8080:files:db,cache
OLDSET=$SET waitset $((3 * P + 15)) t1 files db cache
say "PASS T.5 the call removed: its plan says the two volumes are no longer backed up together, and the next runs are two; declared again, they are one (the plan under web: \"volumes cache, db and files are no longer backed up together ... as cache and files together and db alone\"; then db alone and cache with files; declared again, set ${SET: -8} of all three)"

# ======================================================================================
step "T.8 one member's run fails"
F0=$(rec db t1 failures)
printf 'done\nvolume t1/db failed:the disk is full\n' >"$A/backup-script"
end=$((SECONDS + 3 * P + 15))
while :; do
	OLDSET=$SET waitset $((3 * P + 15)) t1 files cache
	F1=$(rec db t1 failures)
	[ "${F1:-0}" -gt "${F0:-0}" ] && break
	[ "$SECONDS" -ge "$end" ] && fail "db counts no failure within $((3 * P + 15)) s: $F1"
done
LE=$(rec db t1 last_error)
case "$LE" in "set run "*": the disk is full") ;; *) fail "db's last line is \"$LE\"" ;; esac
grep -F " t1/" "$A/sets" | tail -3 | grep -qE "/db( |$)" || fail "db was not in fake-a's last set runs: $(tail -3 "$A/sets")"
rm -f "$A/backup-script"
say "PASS T.8 one member's run fails: the others' records name the set, and the failed one counts a failure (files and cache in set ${SET: -8}; db's failures $F0 to $F1, its line \"$LE\")"

# ======================================================================================
step "T.6 fake-a held to protocol 16"
fake_down a
fake_up a 10-16
N0=$(grep -c " t1/" "$A/sets")
for v in files db cache; do
	OLDAT=$(rec "$v" t1 newest_at) waitalone $((3 * P + 15)) t1 "$v"
done
sleep "$P"
N1=$(grep -c " t1/" "$A/sets")
[ "$N0" = "$N1" ] || fail "fake-a at 16 began a set run: $(tail -1 "$A/sets")"
say "at 16: files, db and cache each backed up alone, newest_set empty; no new line in fake-a's sets"
fake_down a
say "PASS T.6 a fake node held to 16 is sent each order alone, and no record names a set (files, db and cache each with a new backup alone and newest_set empty; fake-a began no set run at 16)"

# ======================================================================================
step "T.7 members on two fake nodes"
# fake-a is stopped (T.6), so pb1 and pb2 are fixed on fake-b; fake-a comes back at 17 after.
fake_up b
apply t7b t7 vol:pb1 vol:pb2 wl:wb:8080:pb1,pb2:
end=$((SECONDS + 30))
until onnode pb1 t7 fake-b && onnode pb2 t7 fake-b; do
	[ "$SECONDS" -ge "$end" ] && fail "pb1 and pb2 are not fixed on fake-b within 30 s: $OUT"
	sleep 0.2
done
fake_up a
apply t7a t7 vol:pa1 vol:pa2 wl:wa:8081:pa1,pa2:wb
end=$((SECONDS + 3 * P + 30))
until [ -s "$A/sets" ] && grep -E "volumes .*pa1" "$A/sets" | grep -q pa2 && [ -s "$B/sets" ] && grep -E "volumes .*pb1" "$B/sets" | grep -q pb2; do
	[ "$SECONDS" -ge "$end" ] && fail "each node did not back up its part as one set within $((3 * P + 30)) s: a: $(grep pa "$A/sets" 2>/dev/null | tail -1); b: $(tail -1 "$B/sets" 2>/dev/null)"
	sleep 0.3
done
LA=$(grep -E "volumes .*pa1" "$A/sets" | grep pa2 | tail -1) LB=$(grep -E "volumes .*pb1" "$B/sets" | grep pb2 | tail -1)
SA=$(say "$LA" | awk '{ print $2 }') SB=$(say "$LB" | awk '{ print $2 }')
[ "$SA" != "$SB" ] || fail "the two parts share one set identifier $SA"
nx 0 view volume pa1 --tenant t7
need "the set spans nodes fake-a and fake-b: each node's part is backed up at its own instant, not one" "view volume pa1"
say "$OUT" | grep -F "set " | head -2
say "PASS T.7 members on two fake nodes: each node's part is one set, and view volume says the set spans nodes (fake-a: set ${SA: -8} of pa1 and pa2; fake-b: set ${SB: -8} of pb1 and pb2; view volume pa1: \"the set spans nodes fake-a and fake-b\")"

# ======================================================================================
step "T restart: the same store without the test period"
fake_down a
fake_down b
stop
start
fake_up a

# ======================================================================================
step "T.3 the set's period is the shortest of its members' (no test period)"
SET3="vol:fast:1m vol:slow:2m wl:fa:8080:fast:sl wl:sl:8081:slow:"
plan t3plan t3 $SET3
say "$OUT" >"$WORK/t3-plan.txt"
need "runs at the set's period, every 1m, which is fast's: its own, every 2m, is longer" "the plan of t3"
need "backed up together with slow" "the plan of t3"
apply t3 t3 $SET3
OLDSET="" waitset 60 t3 fast slow
for v in fast slow; do
	due=$(rec "$v" t3 due_ms)
	py dueis "$SETAT" "$due" 60 || fail "volume $v's next run is due at $due ms, not newest_at $SETAT plus 60 s"
done
say "fast (1m) and slow (2m) backed up in set ${SET: -8} at $SETAT; both due at newest_at + 60 s"
say "PASS T.3 the set runs at the shortest period of its members, and the plan of the member with the longer period says so (the plan under slow: \"runs at the set's period, every 1m, which is fast's: its own, every 2m, is longer\"; both records due one minute after the set's time)"

# ======================================================================================
step "T.9 a change that moves a set's period: the plan says so under the volume written"
# Two volumes at the default period, joined by a call; a9 is then given 1m, as X.w gave
# tasks-files, and the declaration put whole, so b9 is unchanged and prints no line of its own.
apply t9tenant root tenant:t9
SET9="wl:w9a:8080:a9:w9b wl:w9b:8081:b9:"
apply t9 t9 vol:a9 vol:b9 $SET9
ALONG="the set runs at the shortest period among its volumes, so the runs of its other volumes change with this one: "
LEFT="the set it leaves runs at the shortest period among its volumes, so the runs of the volumes it was backed up with change: "
FAST="${ALONG}b9 is backed up every 1m from now, where it was every 1h"
SLOW="${ALONG}b9 is backed up every 1h from now, where it was every 1m"
OFF="${LEFT}b9 is backed up every 1h from now, where it was every 1m"
plan t9fast t9 vol:a9:1m vol:b9 $SET9
say "$OUT" >"$WORK/t9-fast.txt"
need "= volume b9 " "the plan of a9 at 1m"
say "$OUT" | py under "~ volume a9 " "$FAST" || fail "the plan of a9 at 1m does not say under a9: \"$FAST\": $OUT"
apply t9fast t9 vol:a9:1m vol:b9 $SET9
plan t9same t9 vol:a9:1m vol:b9 $SET9
lacks "from now, where" "the plan of the unchanged declaration"
plan t9slow t9 vol:a9 vol:b9 $SET9
say "$OUT" >"$WORK/t9-slow.txt"
say "$OUT" | py under "~ volume a9 " "$SLOW" || fail "the plan of a9's 1m taken out does not say under a9: \"$SLOW\": $OUT"
plan t9off t9 vol:a9:1m:off vol:b9 $SET9
say "$OUT" | py under "~ volume a9 " "$OFF" || fail "the plan of a9's backup off does not say under a9: \"$OFF\": $OUT"
say "PASS T.9 a change that moves a set's period says so in its plan, under the volume written: the set's other volumes whose runs change with it, and the period they now run at, when it shortens the set's period and when it lengthens it (under a9, given 1m: \"b9 is backed up every 1m from now, where it was every 1h\"; its 1m taken out: \"b9 is backed up every 1h from now, where it was every 1m\"; its backup off: \"the set it leaves ... b9 is backed up every 1h\"; b9 unchanged; the declaration planned again unchanged: no such line)"

# ======================================================================================
step "T.10 the control plane started again with fake-a away: no member is ordered alone"
# The independent check's finding: a run decided after the server's start and before the
# node's session came back was ordered for each member alone, since the node's protocol was
# not known. On the server without the test period, t3's set (fast 1m, slow 2m) falls due while
# fake-a is away, and t1's set (files, db and cache, at the default hour) is asked for with a
# backup now as soon as the restarted server answers. fake-a is stopped before the server and
# started again after the due time, so the server knows no session of it until then.
T3FID=$(vid volume fast t3) T3SID=$(vid volume slow t3)
idle() { # until no run is in flight on t1's set and t3's
	local end=$((SECONDS + 60)) v
	while :; do
		v=""
		for t_v in t1/files t1/db t1/cache t3/fast t3/slow; do
			[ -n "$(rec "${t_v#*/}" "${t_v%/*}" run)" ] && v="$v $t_v"
		done
		[ -z "$v" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "a run is still in flight for$v after 60 s"
		sleep 0.3
	done
}
idle
AT3=$(rec fast t3 newest_at)
if [ "$(py left "$AT3" 60)" -lt 15 ]; then
	OLDSET=$(rec fast t3 newest_set) waitset 75 t3 fast slow
	idle
	AT3=$(rec fast t3 newest_at)
fi
OLD1=$(rec db t1 newest_set) OLD3=$(rec fast t3 newest_set)
fake_down a
IX=$( { decs "$FID"; decs "$DBID"; decs "$CID"; decs "$T3FID"; decs "$T3SID"; } | py last)
stop
start
R0=$SECONDS
NEXTGEN_TOKEN=$TOKEN_owner "$BIN" backup now db --tenant t1 --timeout 180s --dir "$D" >"$WORK/t10.out" 2>&1 </dev/null &
QPID=$!
inlog 15 "$WORK/t10.out" "asked for a backup now of t1/db"
ASKED=$(sed -n 's/^asked for a backup now of t1\/db, by owner at \([^ ]*\) .*/\1/p' "$WORK/t10.out" | head -1)
py until "$AT3" -3000 60
nx any explain volume fast --tenant t3
say "$OUT" >"$WORK/t10-explain.txt"
WAITS=$(say "$OUT" | grep -F "has had no session since this control plane started" | head -1)
for id in $FID $DBID $CID $T3FID $T3SID; do
	d=$(decs "$id" | py after "$IX" | grep -E " orders (set )?run ")
	[ -z "$d" ] || fail "a run was ordered while fake-a was away: $(say "$d" | head -2 | cut -c1-240)"
done
kill -0 "$QPID" 2>/dev/null || fail "backup now ended while fake-a was away: $(cat "$WORK/t10.out")"
grep -qF "error[" "$WORK/t10.out" && fail "backup now was refused while fake-a was away: $(cat "$WORK/t10.out")"
[ -n "$WAITS" ] || fail "explain volume fast does not say it waits for fake-a's session: $(head -40 "$WORK/t10-explain.txt")"
AWAY=$((SECONDS - R0))
say "fake-a away $AWAY s from the restart: t3's set due 60 s after $AT3, the ask taken at $ASKED, no run ordered; explain: $(say "$WAITS" | sed 's/^ *//' | cut -c1-200)"
W0=$SECONDS L0=$(wc -l <"$D.out")
fake_up a
wait "$QPID"
QCODE=$? QPID=""
W1=$SECONDS
cat "$WORK/t10.out"
# Why the wait took as long as it did: T.1 to T.9 made many decisions about t1's volumes, so
# a decision budget may hold the lead's next one (C0103) and the set's end waits for it.
HELD=$(tail -n +$((L0 + 1)) "$D.out" | grep -F "warning[C0103] controller:backups" | sed -n 's/.* a decision about \([^ ]*\) .* is held by its decision budget until [0-9]* ms on the running clock, in \([0-9]*\) ms.*/\1 held \2 ms/p' | head -1)
[ "$QCODE" = 0 ] || fail "backup now exited $QCODE once fake-a was back: $(cat "$WORK/t10.out")"
grep -qF "not one instant" "$WORK/t10.out" && fail "backup now printed not one instant: $(cat "$WORK/t10.out")"
ONE=$(sed -n 's/^one time: \([^,]*\), for every volume$/\1/p' "$WORK/t10.out" | head -1)
[ -n "$ONE" ] || fail "backup now printed no one time for every volume: $(cat "$WORK/t10.out")"
OLDSET=$OLD1 waitset 30 t1 files db cache
S1=$SET
OLDSET=$OLD3 waitset 30 t3 fast slow
S3=$SET
for t_ids in "t1:$FID $DBID $CID" "t3:$T3FID $T3SID"; do
	ds=$(for id in ${t_ids#*:}; do decs "$id"; done | py after "$IX")
	n=$(say "$ds" | grep -cF " orders set run ")
	a=$(say "$ds" | grep -cF " orders run ")
	[ "$n" = 1 ] && [ "$a" = 0 ] || fail "${t_ids%%:*}: $n set runs and $a runs alone ordered since the restart, want 1 and 0: $(say "$ds" | grep -F " orders " | cut -c1-200)"
done
say "PASS T.10 the control plane started again with fake-a away, a set's run due and a backup now asked at once: no member is ordered alone before fake-a's session is back; then exactly one set run for each set, and both records name one set (no order in the $AWAY s from the restart to fake-a's return, which passed t3's due time by 3 s; the ask held and not refused, explain: \"... has had no session since this control plane started: no run is ordered, alone or as a set, until it opens one\"; fake-a back: t1 in set ${S1: -8}, t3 in set ${S3: -8}, each ordered by one decision and none alone; backup now ended 0 $((W1 - W0)) s after fake-a was started, one time $ONE; $([ -n "$HELD" ] && echo "controller:backups's decision about $HELD by its decision budget (C0103)" || echo "no decision held by a budget"))"

# ======================================================================================
step "T status"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"
say "PASS status reads undeclared_reads 0"
say "M: invocations of controller:backups for one unrelated workload change, ten volumes in three tenants: $M_LINE"
say "PASS group T"
PASSED=1
