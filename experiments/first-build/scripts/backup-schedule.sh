#!/usr/bin/env bash
# backup-schedule.sh: controller:backups on fake nodes (plans/lose-the-machine.md, slice L1; the
# plan calls this script backup-fake.sh). The controller orders each volume's backup runs on a
# period, the fake node answers each order from its script, and the controller opens R0307
# [stale] on a volume whose backup is stale and R0901 [store-stale] on the backup target when
# the store's own backup.last is old.
#
#   scripts/backup-schedule.sh
#   NEXTGEN=/path/to/nextgen scripts/backup-schedule.sh      # a prebuilt binary
#   BACKUP_PERIOD_S=5 scripts/backup-schedule.sh             # the period, in whole seconds (3)
#
# Everything runs on this machine: a server on loopback and fake nodes. No machine is used.
# PASS L1.9 (what-if) is not shown: what-if evaluates instances, diagnoses and outcomes only.
#
# Steps B.1 and B.2 are release 11's slice B (plans/release-11.md): no run of a volume its node
# has not reported made, and none while every workload that mounts it is held. B.1 starts a
# second fake node, fake-0, whose folder for volumes is a file, so it can make none and reports
# each missing; it is first by name, so a new workload is placed there.
#
# Steps B.3 to B.5 are its fix ("Build log: B fix"): an order of a run is refused when a
# workload that mounts the volume changed after the read, so no order commits after a hold set
# at the moment the run comes due (B.3, with holds aimed at the due time); a retiring workload
# counts with its hold and a volume that no workload mounts is ordered nothing, so a held
# workload's delete orders nothing (B.4, the workload's node stopped first so that it stays
# retiring); and the audit scan decides nothing (B.5).
#
# It needs bash 3.2 and python3, prints each step's result, and on any failure prints the step
# and exits 1. The server runs with the test hooks; an undeclared read by a controller fails it.
#
# What it relies on from nextgen:
#   - the server's test settings NEXTGEN_BACKUP_PERIOD (every volume's period) and the file
#     backup.last in its directory, read every second;
#   - `get KIND NAME --tenant T [--field F] [--at INDEX]`, `decisions --from 1.0 --target ID`
#     printing "INDEX controller:NAME ... REASON [ROWS]", `history --id ID`, `delete`,
#     `status --field last|undeclared_reads`;
#   - controller:backups's reasons: "orders run R", "run R made backup B", "run R failed: LINE",
#     "opens error[R0307] ...", "R0307 ends", "opens error[R0901] ...", "R0901 ends";
#   - the fake node's file DIR/backup-script (done, done-unlisted, failed:LINE, nothing) and its
#     file DIR/orders, one line for each backup order it is sent (internal/fakenode/backups.go);
#   - a fake node keeps each volume as the file DIR/volumes/ID and reports a volume it cannot
#     stat missing; the first node by name is placed first (session.PlaceableFor);
#   - controller:instances's reason "its data now exists there", and controller:backups's
#     "run R is withdrawn" and its waits in `explain`: "has not reported it made", "every
#     workload that mounts it is held", "NAME (retiring)", "no workload mounts it";
#   - `history --id ID` printing "rev R at index I by W, STATE" and then "  hold = VALUE";
#     `get --id ID --field state|index`; `audit` with "C0102" for a decision it made;
#     `status --field audit_decisions`; explain's "its last invocation failed" for a pair whose
#     last invocation failed; and the server's line, on its standard output, "controller:backups:
#     decision refused, read again later: ... the object ID is at rev ... (REASON)".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
P=${BACKUP_PERIOD_S:-3}
SLACK=2 # seconds a controller may be late on a shared machine
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/backup-schedule.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
TOK=$WORK/tokens
D=$WORK/main A=$WORK/agent A0=$WORK/agent0
NODE=fake-a NODE0=fake-0
TARGET=https://backup.example.com/nextgen
STEP="" PID="" NPID="" NPID0="" PASSED=0 OUT="" CODE=0 TOKEN_owner=""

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
	for p in $NPID0 $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $NPID0 $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

start() {
	local i=0
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=${P}s "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	PID=$!
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s: $(tail -3 "$D.err")"
		sleep 0.1
	done
}
stop() {
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
fake_up() {
	mkdir -p "$A"
	NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
		--script "app=listen:8080,early=listen:8081" >>"$WORK/fake.log" 2>&1 &
	NPID=$!
}
fake_down() {
	kill -TERM "$NPID" 2>/dev/null
	wait "$NPID" 2>/dev/null
	NPID=""
}
fake0_up() { # the second fake node, fake-0, for B.1
	mkdir -p "$A0"
	NEXTGEN_TOKEN="$(cat "$WORK/token.node0")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE0" --dir "$A0" \
		--script "late=listen:8082" >>"$WORK/fake0.log" 2>&1 &
	NPID0=$!
}
fake0_down() { # B.4
	kill -TERM "$NPID0" 2>/dev/null
	wait "$NPID0" 2>/dev/null
	NPID0=""
}
answer() { printf '%s\n' "$1" >"$A/backup-script"; } # what the fake node answers each new run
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
inlog() {
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2")"
		sleep 0.2
	done
}
at() { local l; l=$(decs "$1" 0.0 | tail -1); say "${l%% *}" | grep -E "^[0-9]+\.[0-9]+$" || say 0.0; } # the newest decision about ID
# decs ID FROM: the decisions about ID after index FROM (exclusive), one a line.
decs() {
	nx 0 decisions --from 1.0 --target "$1"
	say "$OUT" | py after "$2"
}
# waitdec SECS ID FROM TEXT: until a decision about ID after FROM has TEXT; prints its line.
waitdec() {
	local end=$(($(date +%s) + $1)) l
	while :; do
		l=$(decs "$2" "$3" | grep -F -- "$4" | head -1)
		[ -n "$l" ] && { say "$l"; return 0; }
		[ "$(date +%s)" -ge "$end" ] && fail "no decision about $2 after $3 has \"$4\" within $1 s: $(decs "$2" "$3" | tail -4)"
		sleep 0.1
	done
}
field() { nx 0 get "$1" "$2" --tenant "$3" --field "$4"; say "$OUT"; }
# diag NAME TENANT: the newest diagnosis of that name (identities sort by time); sets DID, and
# FACTS and DSTATE from its fields.
diag() {
	nx 0 list diagnosis --tenant "$2"
	DID=$(say "$OUT" | awk -v n="$1" '$1 == n { print $2 }' | sort | tail -1)
	[ -n "$DID" ] || fail "no diagnosis named $1 in $2: $OUT"
	nx 0 get --id "$DID"
	FACTS=$(say "$OUT" | py getfield facts)
	DSTATE=$(say "$OUT" | py getfield state)
}
fieldq() { nx any get "$1" "$2" --tenant "$3" --field "$4"; [ "$CODE" = 0 ] && say "$OUT"; } # empty when not there
py() { python3 -I "$WORK/backup.py" "$@"; }

cat >"$WORK/backup.py" <<'PY'
import datetime, json, re, sys, time

cmd, args = sys.argv[1], sys.argv[2:]

def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}

def out(*changes):
    print(json.dumps({"changes": list(changes)}))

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

if cmd == "tenant":
    out(put("tenant", args[0], {"description": "made by scripts/backup-schedule.sh"}))
elif cmd == "target":  # target ADDRESS
    out(put("backup_target", "default", {"address": args[0], "credential": "backup-target"}))
elif cmd == "app":  # app: workload app mounting data (backed up) and cold (backup off)
    out(put("volume", "data", {"class": "pinned", "size": "1Gi"}),
        put("volume", "cold", {"class": "pinned", "size": "1Gi", "backup": "off"}),
        put("workload", "app", {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 8080}],
                                "mounts": [{"volume": "data", "path": "/data"}, {"volume": "cold", "path": "/cold"}]}))
elif cmd == "early":  # early [HOLD]: workload early mounting volume early, held when HOLD is given
    w = {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 8081}], "mounts": [{"volume": "early", "path": "/early"}]}
    if args:
        w["hold"] = args[0]
    out(put("volume", "early", {"class": "pinned", "size": "1Gi"}), put("workload", "early", w))
elif cmd == "late":  # late: workload late mounting volume late (B.1)
    out(put("volume", "late", {"class": "pinned", "size": "1Gi"}),
        put("workload", "late", {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 8082}],
                                "mounts": [{"volume": "late", "path": "/late"}]}))
elif cmd == "vw":  # vw NAME PORT [HOLD]: volume NAME and workload NAME mounting it (B.3, B.4)
    w = {"image": "docker.io/library/busybox:1.37", "ports": [{"port": int(args[1])}], "mounts": [{"volume": args[0], "path": "/" + args[0]}]}
    if len(args) > 2:
        w["hold"] = args[2]
    out(put("volume", args[0], {"class": "pinned", "size": "1Gi"}), put("workload", args[0], w))
elif cmd == "wl":  # wl NAME PORT VOLUME: workload NAME mounting VOLUME, not held (B.4)
    out(put("workload", args[0], {"image": "docker.io/library/busybox:1.37", "ports": [{"port": int(args[1])}],
                                  "mounts": [{"volume": args[2], "path": "/" + args[2]}]}))
elif cmd == "del":  # del KIND NAME
    print(json.dumps({"changes": [{"op": "delete", "kind": args[0], "name": args[1]}]}))
elif cmd == "until":  # until T OFF-MS PERIOD-S: sleeps until OFF-MS before T plus the period
    d = ts(args[0]) + float(args[2]) - float(args[1]) / 1000 - time.time()
    if d > 0:
        time.sleep(d)
elif cmd == "underhold":  # underhold HISTORY: the orders on stdin held against the workload's hold
    revs, cur = [], None
    for line in open(args[0]):
        m = re.match(r"^rev \S+ at index (\d+\.\d+) by \S+, (\S+)", line)
        if m:
            cur = {"idx": idx(m.group(1)), "state": m.group(2), "hold": "none"}
            revs.append(cur)
        m = re.match(r'^\s+hold = "?(\w+)"?', line)
        if m and cur:
            cur["hold"] = m.group(1)
    holds = sum(1 for i in range(1, len(revs)) if revs[i]["hold"] != "none" and revs[i - 1]["hold"] == "none")
    orders, bad = 0, []
    for line in sys.stdin:
        f = line.split(" ", 1)
        if not re.match(r"^\d+\.\d+$", f[0]) or " orders run " not in line:
            continue
        orders += 1
        before = [r for r in revs if r["idx"] < idx(f[0])]
        if before and before[-1]["hold"] != "none":
            bad.append("%s, after the revision at %d.%d with hold %s: %s" % (f[0], before[-1]["idx"][0], before[-1]["idx"][1], before[-1]["hold"], line.strip()[:200]))
    print(holds, orders, len(bad))
    for b in bad:
        print(b)
elif cmd == "now":
    print("%.3f" % time.time())
elif cmd == "since":  # since T: seconds from T (a Unix time or RFC 3339) to now
    t = float(args[0]) if re.match(r"^[0-9.]+$", args[0]) else ts(args[0])
    print("%.2f" % (time.time() - t))
elif cmd == "diff":  # diff A B: seconds from time A to time B
    def any_t(s):
        return float(s) if re.match(r"^[0-9.]+$", s) else ts(s)
    print("%.3f" % (any_t(args[1]) - any_t(args[0])))
elif cmd == "le":  # le A B: exit 0 when A <= B (numbers)
    sys.exit(0 if float(args[0]) <= float(args[1]) else 1)
elif cmd == "after":  # after INDEX: the decision lines on stdin after INDEX
    for line in sys.stdin:
        f = line.split(" ", 1)
        if re.match(r"^\d+\.\d+$", f[0]) and idx(f[0]) > idx(args[0]):
            sys.stdout.write(line)
elif cmd == "secs":  # secs SPAN: "1h2m3s" or "450ms" in seconds
    s, total = args[0], 0.0
    for n, u in re.findall(r"(\d+)(ms|h|m|s)", s):
        total += int(n) * {"h": 3600, "m": 60, "s": 1, "ms": 0.001}[u]
    print("%.3f" % total)
elif cmd == "getfield":  # getfield NAME: a field's value in get's output on stdin, unquoted
    for line in sys.stdin:
        m = re.match(r"^\s+\d+ (\S+)\s+(.*)$", line)
        if m and m.group(1) == args[0]:
            v = m.group(2).strip()
            print(json.loads(v) if v.startswith('"') else v)
            break
elif cmd == "fact":  # fact NAME: a field of the facts JSON on stdin
    print(json.loads(sys.stdin.read()).get(args[0], ""))
elif cmd == "second":  # second T: T truncated to the second, as the facts write it
    print(datetime.datetime.fromtimestamp(int(ts(args[0])), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
elif cmd == "last":  # last OK GOOD-AGE-S [ERROR]: a backup.last whose good run is GOOD-AGE-S old
    now = time.time()
    good = datetime.datetime.fromtimestamp(now - float(args[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    this = datetime.datetime.fromtimestamp(now, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    ok = args[0] == "ok"
    print(json.dumps({"time": good if ok else this, "index": "1.9", "id": "aa" * 32 if ok else "", "ok": ok,
                      "error": "" if ok else args[2], "good_time": good, "good_id": "aa" * 32}))
else:
    sys.exit("backup.py: unknown command " + cmd)
PY

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m), a period of $P s"

# ======================================================================================
step "0 A server, a tenant, the backup target and a fake node"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
"$BIN" token add --file "$TOK" --node "$NODE0" | tail -1 >"$WORK/token.node0"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
start
py tenant a >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
umask 077
printf 'nextgen' >"$WORK/cred.user"
printf 'not-a-real-password' >"$WORK/cred.pass"
nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
rm -f "$WORK/cred.user" "$WORK/cred.pass"
fake_up
inlog 30 "$WORK/fake.log" "welcomed "
# Half of L1.8, before there is a target: volume early is made on the node, and for two periods
# it is ordered nothing and has no diagnosis. (A target cannot be deleted in this stage, P0504,
# so a volume with no target is shown before one is declared.)
py early >"$WORK/early.json"
nx 0 apply -f "$WORK/early.json" --tenant a
nx 0 get volume early --tenant a --field id
EID=$OUT
inlog 30 "$WORK/fake.log" "volume a/early"
sleep $((2 * P + 1))
nx any get volume_backup early --tenant a
[ "$CODE" != 0 ] || fail "volume early has a volume_backup record with no target: $OUT"
[ -e "$A/orders" ] && fail "the fake node was sent an order with no target: $(cat "$A/orders")"
decs "$EID" 0.0 | grep -F 'diagnosis' && fail "a diagnosis about volume early with no target"
decs "$EID" 0.0 | grep -F 'controller:backups' && fail "controller:backups decided about volume early with no target"
L18A="volume early, made with no target: in $((2 * P + 1)) s no volume_backup record, no order, no decision of controller:backups, no diagnosis"
say "  $L18A"
py target "$TARGET" >"$WORK/target.json"
nx 0 plan -f "$WORK/target.json" --tenant root
nx 0 apply -f "$WORK/target.json" --tenant root
nx 0 get backup_target default --tenant root --field id
TID=$OUT
say "backup target $TARGET ($TID); fake node $NODE welcomed"

# ======================================================================================
step "L1.1 A volume with a target is ordered a run"
T0=$(py now)
py app >"$WORK/app.json"
nx 0 apply -f "$WORK/app.json" --tenant a
nx 0 get volume data --tenant a --field id
VID=$OUT
nx 0 get volume cold --tenant a --field id
CID=$OUT
end=$((SECONDS + P + 30))
until NEWEST=$(fieldq volume_backup data a newest) && [ -n "$NEWEST" ] && [ "$NEWEST" != '""' ]; do
	[ "$SECONDS" -ge "$end" ] && fail "volume data has no good backup $((P + 30)) s after its apply: $(decs "$VID" 0.0 | tail -3)"
	sleep 0.2
done
FIRST=$(decs "$VID" 0.0 | grep -F ' orders run ' | head -1)
FIDX=${FIRST%% *}
nx 0 get volume_backup data --tenant a --at "$FIDX" --field run_at
RUN0_AT=$OUT
ORDERED=$(py diff "$T0" "$RUN0_AT")
py le "$ORDERED" "$P" || fail "volume data's first run was ordered $ORDERED s after the apply, past one period ($P s): $FIRST"
NEWEST_AT=$(field volume_backup data a newest_at)
BYTES=$(field volume_backup data a newest_bytes)
LISTED=$(field volume_backup data a listed)
case $NEWEST in [0-9a-f]*) [ ${#NEWEST} = 64 ] || fail "newest is not a backup's identifier: $NEWEST" ;; *) fail "newest: $NEWEST" ;; esac
py since "$NEWEST_AT" >/dev/null || fail "newest_at does not read as a time: $NEWEST_AT"
[ "$BYTES" -gt 0 ] || fail "newest_bytes: $BYTES"
nx 0 get volume_backup data --tenant a
say "$OUT" | grep -E ' (newest|newest_at|newest_bytes|listed) ' | sed 's/^/  /'
grep -F "backup a/data run" "$A/orders" | head -1 | sed 's/^/  the fake node noted: /'
grep -qF " repository $TARGET/root.a.data" "$A/orders" || fail "the order names no repository $TARGET/root.a.data: $(head -2 "$A/orders")"
say "PASS L1.1 a volume with a target is ordered a run within one period of being made, and get backup shows the newest good one's identifier, time and size (ordered $ORDERED s after the apply, period $P s; get volume_backup data: newest ${NEWEST:0:12}..., newest_at $NEWEST_AT, newest_bytes $BYTES, listed $LISTED)"

# ======================================================================================
step "L1.2 Five periods, five runs, one at a time"
I0=$FIDX
end=$((SECONDS + 6 * P + 20))
while :; do
	n=$(decs "$VID" "$I0" | grep -cF ' made backup ')
	[ "$n" -ge 6 ] && break
	[ "$SECONDS" -ge "$end" ] && fail "only $n good runs in $((6 * P + 20)) s: $(decs "$VID" "$I0" | tail -4)"
	sleep 0.5
done
# Each decision about data from the first order: an order must follow the end of the run
# before it, and come at least a period after the newest good backup's time.
decs "$VID" 0.0 | grep -F 'controller:backups' >"$WORK/l12.txt"
inflight="" prevgood="" k=0 gaps="" firstgood="" fifth=""
while read -r line; do
	ix=${line%% *}
	case $line in *" made backup "* | *" failed: "* | *" ends"*) inflight="" ;; esac
	case $line in *" made backup "*)
		nx 0 get volume_backup data --tenant a --at "$ix" --field newest_at
		prevgood=$OUT
		[ -z "$firstgood" ] && firstgood=$OUT
		;;
	esac
	case $line in *" orders run "*)
		[ -z "$inflight" ] || fail "a run was ordered while run $inflight was in flight: $line"
		inflight=$(say "$line" | sed -n 's/.* orders run \([0-9a-f]*\) .*/\1/p')
		if [ -n "$prevgood" ]; then
			nx 0 get volume_backup data --tenant a --at "$ix" --field run_at
			g=$(py diff "$prevgood" "$OUT")
			py le "$P" "$g" || fail "a run was ordered $g s after the newest good backup, earlier than a period ($P s): $line"
			k=$((k + 1))
			gaps="$gaps $g"
			[ $k = 5 ] && fifth=$OUT
		fi
		;;
	esac
done <"$WORK/l12.txt"
[ "$k" -ge 5 ] || fail "only $k runs after the first good backup: $(tail -4 "$WORK/l12.txt")"
SPAN5=$(py diff "$firstgood" "$fifth")
py le "$SPAN5" "$((5 * P + SLACK))" || fail "the fifth run after the first good backup was ordered $SPAN5 s after it, past five periods ($((5 * P)) s) and $SLACK s"
say "  each run ordered after the newest good backup by (s):$gaps"
say "PASS L1.2 over five periods there are five runs, one at a time, none earlier than a period after the last (the fifth ordered $SPAN5 s after the first good backup; $((5 * P)) s is five periods)"

# ======================================================================================
stale_open() { # stale_open WHAT FROM GOOD: waits for R0307 on data after FROM; sets FACTS, AGE
	local l
	l=$(waitdec $((2 * P + SLACK + 10)) "$VID" "$2" "opens error[R0307]")
	diag data a
	AGE=$(say "$FACTS" | py fact age)
	AGE_S=$(py secs "$AGE")
	py le "$AGE_S" "$((2 * P + SLACK))" || fail "$1: R0307 opened $AGE after the last good backup, past two periods ($((2 * P)) s) and $SLACK s: $l"
	py le "$((2 * P - 1))" "$AGE_S" || fail "$1: R0307 opened $AGE after the last good backup, before two periods ($((2 * P)) s): $l"
	[ "$(say "$FACTS" | py fact target)" = "$TARGET" ] || fail "$1: R0307's target: $FACTS"
	[ "$(say "$FACTS" | py fact newest)" = "$(py second "$3")" ] || fail "$1: R0307's newest is not the last good backup's time $3: $FACTS"
	say "  $l"
	say "  facts: $FACTS"
}
# good_now: the newest good backup's time, once no run started under the old answer can finish.
good_now() { sleep 0.3; field volume_backup data a newest_at; }

step "L1.3 The node fails every run"
FROM=$(at "$VID")
answer "failed:the target refused the credential: 403 Forbidden"
GOOD=$(good_now)
stale_open "failed" "$FROM" "$GOOD"
FAILS=$(say "$FACTS" | py fact failures)
[ "${FAILS:-0}" -ge 1 ] || fail "R0307 says no run failed: $FACTS"
case "$(say "$FACTS" | py fact line)" in *"403 Forbidden"*) ;; *) fail "R0307 does not carry the node's line: $FACTS" ;; esac
say "PASS L1.3 the node fails every run from now: [stale] opens within two periods of the last good backup, and names the target, the newest good time and the node's line (opened $AGE after the last good backup at $GOOD; $FAILS runs failed; two periods are $((2 * P)) s)"

# ======================================================================================
step "L1.5 The next good run closes it"
FROM=$(at "$VID")
answer done
CLOSE=$(waitdec $((P + SLACK + 5)) "$VID" "$FROM" "R0307 ends")
say "  $CLOSE"
nx 0 history --id "$DID"
say "$OUT" | sed 's/^/  /' | head -40
need "open" "the history of R0307"
need "ended" "the history of R0307"
need "ready" "the history of R0307"
OPENED_IX=$(decs "$VID" 0.0 | grep -F "opens error[R0307]" | head -1)
OPENED_IX=${OPENED_IX%% *}
CLOSED_IX=${CLOSE%% *}
L15="PASS L1.5 the next good run closes it, and history shows when it was open (R0307 $DID opened at index $OPENED_IX and ended ready at $CLOSED_IX)"

# ======================================================================================
step "L1.4 The node answers nothing"
FROM=$(at "$VID")
answer nothing
GOOD=$(good_now)
stale_open "silent" "$FROM" "$GOOD"
# The run ordered a period after the last good one is counted failed a period after its order,
# at about the moment R0307 opens, so the line is empty or says the node did not end it.
LINE=$(say "$FACTS" | py fact line)
case $LINE in "" | *"did not end run"*) ;; *) fail "R0307's line, for a node that answers nothing: $FACTS" ;; esac
say "PASS L1.4 the node answers nothing: [stale] opens within the same bound (opened $AGE after the last good backup; the node's line: ${LINE:-none, as no run had yet been counted failed})"
say "$L15"
FROM=$(at "$VID")
answer done
waitdec $((P + SLACK + 5)) "$VID" "$FROM" "R0307 ends" | sed 's/^/  /'

step "L1.3a A run done whose backup the target does not list is not good"
FROM=$(at "$VID")
answer done-unlisted
GOOD=$(good_now)
stale_open "unlisted" "$FROM" "$GOOD"
case "$(say "$FACTS" | py fact line)" in *"does not list"*) ;; *) fail "R0307's line does not say the target lists nothing: $FACTS" ;; esac
say "PASS L1.3a (added) a run the node reports done whose backup the target does not list is a failure: [stale] opens within the same bound (opened $AGE after the last good backup)"
FROM=$(at "$VID")
answer done
waitdec $((P + SLACK + 5)) "$VID" "$FROM" "R0307 ends" | sed 's/^/  /'

# ======================================================================================
step "L1.6 The control plane is stopped for three periods"
sleep 0.5
GOOD=$(field volume_backup data a newest_at)
FROM=$(at "$VID")
fake_down
stop
say "  stopped the server and the fake node; the last good backup was at $GOOD"
sleep $((3 * P))
start
UP=$(py now)
L=$(waitdec $((P + 10)) "$VID" "$FROM" "opens error[R0307]")
SEEN=$(py since "$UP")
py le "$SEEN" "$P" || fail "R0307 was open $SEEN s after the server started, past one period: $L"
decs "$VID" "$FROM" >"$WORK/l16.txt"
grep -F ' made backup ' "$WORK/l16.txt" && fail "a run reported before the fake node came back"
say "  $L"
diag data a
say "  facts: $FACTS"
fake_up
CLOSE=$(waitdec $((P + SLACK + 20)) "$VID" "$FROM" "R0307 ends")
say "  after the fake node came back: $CLOSE"
say "PASS L1.6 the control plane is stopped for three periods: at its start [stale] is open before any new run reports (open $SEEN s after the server was up, with the fake node still down; it ended at the first good run once the node came back)"

# ======================================================================================
step "L1.7 backup.last and R0901"
FROM=$(at "$TID")
py last failed 10800 "the backup target refused the store's run: 503 Service Unavailable" >"$D/backup.last.new"
mv "$D/backup.last.new" "$D/backup.last"
L=$(waitdec 10 "$TID" "$FROM" "opens error[R0901]")
say "  $L"
diag default root
say "  facts: $FACTS"
[ "$(say "$FACTS" | py fact target)" = "$TARGET" ] || fail "R0901's target: $FACTS"
case "$(say "$FACTS" | py fact error)" in *"503"*) ;; *) fail "R0901 does not carry the run's line: $FACTS" ;; esac
FROM=$(at "$TID")
py last ok 5 >"$D/backup.last.new"
mv "$D/backup.last.new" "$D/backup.last"
L2=$(waitdec 10 "$TID" "$FROM" "R0901 ends")
say "  $L2"
say "PASS L1.7 backup.last older than its hour opens [store-stale] on the target; a newer one closes it (a good run 3 h old, the timer's hour 1 h: opened at ${L%% *}; a good run 5 s old: ended at ${L2%% *})"

# ======================================================================================
step "L1.8 A volume with backup off, and a volume with no target"
# Volume cold, declared backup off and mounted beside data since L1.1, through every step above.
nx any get volume_backup cold --tenant a
[ "$CODE" != 0 ] || fail "volume cold has a volume_backup record: $OUT"
grep -F "backup a/cold run" "$A/orders" && fail "volume cold was ordered a run"
decs "$CID" 0.0 | grep -F 'diagnosis' && fail "a diagnosis about volume cold"
decs "$CID" 0.0 | grep -F 'controller:backups' && fail "controller:backups decided about volume cold"
# Volume early, once the target was declared, was backed up like data.
nx 0 get volume_backup early --tenant a --field newest
[ -n "$OUT" ] && [ "$OUT" != '""' ] || fail "volume early has no good backup since the target was declared"
say "  $L18A; once the target was declared it was backed up (newest ${OUT:0:12}...)"
say "  volume cold (backup off), mounted beside data through every step: no volume_backup record, no order, no decision of controller:backups, no diagnosis"
say "PASS L1.8 a volume with backup off, and a volume with no target, are ordered nothing and have no diagnosis"

say ""
say "SKIP L1.9 what-if with the node silent names the volumes whose backups would stop: what-if evaluates controller:instances, diagnoses and outcomes only (internal/controllers/whatif.go), so the line is dropped, as the plan allows"

# ======================================================================================
step "B.1 A volume its node has not reported made"
# fake-0's folder for volumes is a file: it can make no volume, and reports each one missing.
# Its answer to a backup order, were one sent, is a failure, so a run ordered would be counted.
mkdir -p "$A0"
: >"$A0/volumes"
printf '%s\n' "failed:the volume is not made on this node: nothing to back up" >"$A0/backup-script"
fake0_up
inlog 30 "$WORK/fake0.log" "welcomed "
py late >"$WORK/late.json"
nx 0 apply -f "$WORK/late.json" --tenant a
nx 0 get volume late --tenant a --field id
LID=$OUT
end=$((SECONDS + 30))
until [ "$(fieldq volume_node late a node)" = "$NODE0" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "volume late is not fixed on $NODE0 within 30 s (node: $(fieldq volume_node late a node)): $(decs "$LID" 0.0 | tail -3)"
	sleep 0.2
done
inlog 30 "$WORK/fake0.log" "volume a/late missing"
WAIT=$((2 * P + SLACK))
sleep $WAIT
decs "$LID" 0.0 >"$WORK/b1.txt"
grep -F 'controller:backups' "$WORK/b1.txt" && fail "controller:backups decided about volume late before its node reported it made"
nx any get volume_backup late --tenant a
[ "$CODE" != 0 ] || fail "volume late has a volume_backup record before its node reported it made: $OUT"
grep -F "backup a/late run" "$A0/orders" 2>/dev/null && fail "$NODE0 was sent a backup order for volume late before it reported it made"
CONTENTS=$(field volume_node late a contents)
[ "$CONTENTS" = new ] || fail "volume late's contents read $CONTENTS while $NODE0 reports it missing"
nx 0 explain volume late --tenant a
need "has not reported it made" "explain volume late"
say "$OUT" | grep -F 'has not reported it made' | head -1 | sed 's/^ */  /'
say "  volume late, fixed on $NODE0 and reported missing there, contents $CONTENTS: in $WAIT s no decision of controller:backups, no volume_backup record, no order"
printf 'done\n' >"$A0/backup-script"
rm -f "$A0/volumes"
T1=$(py now)
MADEL=$(waitdec 90 "$LID" 0.0 "its data now exists there")
MADE_IX=${MADEL%% *}
say "  $MADEL" | cut -c1-200
ORDL=$(waitdec $((P + SLACK + 5)) "$LID" "$MADE_IX" " orders run ")
ORD_IX=${ORDL%% *}
FIRST=$(decs "$LID" 0.0 | grep -F ' orders run ' | head -1)
[ "${FIRST%% *}" = "$ORD_IX" ] || fail "volume late's first run was ordered before its contents read existing: $FIRST"
GOODL=$(waitdec $((P + SLACK + 5)) "$LID" "$ORD_IX" " made backup ")
say "  $ORDL" | cut -c1-200
say "  $GOODL" | cut -c1-200
FAILS=$(field volume_backup late a failures)
[ "$FAILS" = 0 ] || fail "volume late's record counts $FAILS failures"
MADE_S=$(py since "$T1")
say "PASS a volume its node has not reported made has no run ordered and no failure counted; the run is ordered when the node reports it made (on $NODE0 with the volume missing: $WAIT s with no decision of controller:backups, no record, no order; once the node could make it, the volume read existing at index $MADE_IX, the first run was ordered at $ORD_IX and was good, failures $FAILS; $MADE_S s from the fix to now, most of it the instance's restart backoff)"

# ======================================================================================
step "B.2 A volume whose every workload is held"
# Volume early, mounted by workload early alone and backed up every period since L1.8.
py early recovering >"$WORK/early-held.json"
nx 0 apply -f "$WORK/early-held.json" --tenant a
nx 0 get workload early --tenant a --field index
HIX=$OUT
sleep 1
N1=$(grep -cF "backup a/early run" "$A/orders")
sleep $((WAIT - 1))
N2=$(grep -cF "backup a/early run" "$A/orders")
decs "$EID" "$HIX" >"$WORK/b2.txt"
grep -F ' orders run ' "$WORK/b2.txt" && fail "a run of volume early was ordered under the hold"
grep -F 'opens error[R0307]' "$WORK/b2.txt" && fail "R0307 opened on volume early under the hold"
[ "$N1" = "$N2" ] || fail "fake-a was sent $((N2 - N1)) backup orders for volume early under the hold"
WD=$(grep -F ' is withdrawn' "$WORK/b2.txt" | head -1)
nx 0 explain volume early --tenant a
need "every workload that mounts it is held" "explain volume early"
say "$OUT" | grep -F 'every workload that mounts it is held' | head -1 | sed 's/^ */  /'
[ -n "$WD" ] && say "  $WD" | cut -c1-200
say "  held at index $HIX: in $WAIT s no run ordered, no R0307, and fake-a sent no new order ($N2 orders for a/early before and after)"
py early none >"$WORK/early-lift.json" # a lift sets "hold": "none" (P0523 refuses a put that leaves it out)
T2=$(py now)
nx 0 apply -f "$WORK/early-lift.json" --tenant a
nx 0 get workload early --tenant a --field index
LIX=$OUT
ORDL=$(waitdec $((P + SLACK)) "$EID" "$LIX" " orders run ")
ORD_IX=${ORDL%% *}
nx 0 get volume_backup early --tenant a --at "$ORD_IX" --field run_at
LIFTED=$(py diff "$T2" "$OUT")
py le "$LIFTED" "$P" || fail "volume early's run was ordered $LIFTED s after the hold was lifted, past a period ($P s): $ORDL"
GOODL=$(waitdec $((P + SLACK + 5)) "$EID" "$ORD_IX" " made backup ")
say "  $ORDL" | cut -c1-240
say "  $GOODL" | cut -c1-200
STALE="R0307 did not open"
case $ORDL in *"opens error[R0307]"*)
	waitdec $((P + SLACK + 5)) "$EID" "$ORD_IX" "R0307 ends" >/dev/null
	STALE="R0307 opened with the order, the newest good backup being more than two periods old, and ended at the good run"
	;;
esac
say "PASS a volume whose every workload is held has no run ordered; one is ordered when a hold lifts (held $WAIT s from index $HIX with no order; lifted at $LIX, a run ordered $LIFTED s after and good; $STALE)"

nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
say "PASS status reads undeclared_reads 0"

# ======================================================================================
step "B.3 Holds set at the moment a run comes due"
# Workload aim mounts volume aim, alone. Each round lifts the hold, waits for the good run the
# lift orders, then sets the hold OFF ms before the next run comes due, by the newest good
# backup's time and the period. An invocation that read before the hold and orders the run is
# refused if it would commit after it (D0101: the workload is at another revision), and the
# controller is invoked again with the hold in view.
py vw aim 8083 >"$WORK/aim.json"
py vw aim 8083 none >"$WORK/aim-lift.json"
py vw aim 8083 recovering >"$WORK/aim-held.json"
nx 0 apply -f "$WORK/aim.json" --tenant a
nx 0 get volume aim --tenant a --field id
AID=$OUT
nx 0 get workload aim --tenant a --field id
AWID=$OUT
end=$((SECONDS + 60))
until N=$(fieldq volume_backup aim a newest) && [ -n "$N" ] && [ "$N" != '""' ]; do
	[ "$SECONDS" -ge "$end" ] && fail "volume aim has no good backup 60 s after its apply: $(decs "$AID" 0.0 | tail -3)"
	sleep 0.2
done
NODEAIM=$(field volume_node aim a node)
AIMED=0
for off in 160 140 120 100 80 60 40 20 0 150 130 110 90 70 50 30 10 155 135 115 95 75 55 35 15 5 145 125 105 85 65 45 25 0 60 30; do
	OLDN=$(fieldq volume_backup aim a newest_at)
	[ "$AIMED" -gt 0 ] && nx 0 apply -f "$WORK/aim-lift.json" --tenant a
	end=$((SECONDS + P + 6))
	until NA=$(fieldq volume_backup aim a newest_at) && [ "$NA" != "$OLDN" ] && R=$(fieldq volume_backup aim a run) && { [ -z "$R" ] || [ "$R" = '""' ]; }; do
		[ "$SECONDS" -ge "$end" ] && fail "no good run of volume aim within $((P + 6)) s (round $((AIMED + 1))): $(decs "$AID" 0.0 | tail -3)"
		sleep 0.05
	done
	py until "$NA" "$off" "$P"
	nx 0 apply -f "$WORK/aim-held.json" --tenant a
	AIMED=$((AIMED + 1))
	sleep 0.7
done
sleep $((P + 1))
nx 0 history --id "$AWID"
say "$OUT" >"$WORK/aim-history.txt"
decs "$AID" 0.0 >"$WORK/aim-decs.txt"
py underhold "$WORK/aim-history.txt" <"$WORK/aim-decs.txt" >"$WORK/aim-check.txt"
read -r HOLDS ORDERS BAD <"$WORK/aim-check.txt"
[ "$BAD" = 0 ] || fail "$BAD orders of volume aim were committed after a hold: $(tail -n +2 "$WORK/aim-check.txt" | head -4)"
[ "$HOLDS" = "$AIMED" ] || fail "workload aim's history shows $HOLDS holds set, not the $AIMED aimed"
REFUSED=$(grep -F 'controller:backups: decision refused' "$D.out" | grep -F "the object $AWID is at rev" | grep -cF ' orders run ')
# Every order the node was sent is one a committed decision names: a refused order is not sent.
AO=$A/orders
[ "$NODEAIM" = "$NODE0" ] && AO=$A0/orders
SENT=0
for r in $(grep -F "backup a/aim run" "$AO" | sed -n 's/.* run \([^ ]*\).*/\1/p'); do
	SENT=$((SENT + 1))
	grep -qF " orders run ${r: -8} " "$WORK/aim-decs.txt" || fail "$NODEAIM was sent run $r of volume aim, which no committed decision orders"
done
WDN=$(grep -cF ' is withdrawn' "$WORK/aim-decs.txt")
nx 0 explain volume aim --tenant a
need "every workload that mounts it is held (aim)" "explain volume aim"
lacks "its last invocation failed" "explain volume aim"
say "PASS holds set at the moment a run comes due: no order is committed at or after the hold's index ($AIMED holds aimed at the due time, $REFUSED orders refused and decided again)"
say "  $ORDERS orders of volume aim in all, none at an index after a revision of aim with a hold; $NODEAIM was sent $SENT, each named by a committed order; $WDN runs ordered before a hold and withdrawn at it; explain: held, and no failed invocation in this run's memory"

# ======================================================================================
step "B.4 A held workload that is deleted"
# Workload gone mounts volume gone, alone. Its node is stopped first, so its instance is not
# reported stopped and the workload, held and then deleted, stays retiring until the node is
# back. A workload that is not held then mounts the volume.
py vw gone 8084 >"$WORK/gone.json"
py vw gone 8084 recovering >"$WORK/gone-held.json"
py del workload gone >"$WORK/gone-del.json"
py wl back 8085 gone >"$WORK/back.json"
nx 0 apply -f "$WORK/gone.json" --tenant a
nx 0 get volume gone --tenant a --field id
GID=$OUT
nx 0 get workload gone --tenant a --field id
GWID=$OUT
end=$((SECONDS + 60))
until N=$(fieldq volume_backup gone a newest) && [ -n "$N" ] && [ "$N" != '""' ]; do
	[ "$SECONDS" -ge "$end" ] && fail "volume gone has no good backup 60 s after its apply: $(decs "$GID" 0.0 | tail -3)"
	sleep 0.2
done
NODEG=$(field volume_node gone a node)
if [ "$NODEG" = "$NODE0" ]; then fake0_down; else fake_down; fi
nx 0 apply -f "$WORK/gone-held.json" --tenant a
nx 0 get workload gone --tenant a --field index
GHIX=$OUT
nx 0 apply -f "$WORK/gone-del.json" --tenant a
nx 0 get --id "$GWID" --field state
[ "$OUT" = retiring ] || fail "workload gone is $OUT after its delete, with its node stopped; the step needs it retiring"
nx 0 get --id "$GWID" --field index
GDIX=$OUT
sleep $WAIT
nx 0 get --id "$GWID" --field state
[ "$OUT" = retiring ] || fail "workload gone is $OUT $WAIT s after its delete, with its node stopped; the step needs it retiring"
decs "$GID" "$GHIX" | grep -F ' orders run ' && fail "a run of volume gone was ordered while its held workload retires"
nx 0 explain volume gone --tenant a
need "every workload that mounts it is held (gone (retiring))" "explain volume gone"
RET=$(say "$OUT" | grep -F 'every workload that mounts it is held' | head -1 | sed 's/^ *//')
if [ "$NODEG" = "$NODE0" ]; then fake0_up; else fake_up; fi
end=$((SECONDS + 60))
until nx 0 get --id "$GWID" --field state && [ "$OUT" = retired ]; do
	[ "$SECONDS" -ge "$end" ] && fail "workload gone is still $OUT 60 s after its node came back"
	sleep 0.3
done
nx 0 get --id "$GWID" --field index
GTIX=$OUT
sleep $WAIT
decs "$GID" "$GHIX" | grep -F ' orders run ' && fail "a run of volume gone was ordered after its held workload was gone"
nx 0 explain volume gone --tenant a
need "no workload mounts it" "explain volume gone"
GONE=$(say "$OUT" | grep -F 'no workload mounts it' | head -1 | sed 's/^ *//')
say "  held at $GHIX, deleted at $GDIX, retiring $WAIT s with no order; $RET" | cut -c1-260
say "  retired at $GTIX, then $WAIT s with no order; $GONE" | cut -c1-260
nx 0 apply -f "$WORK/back.json" --tenant a
nx 0 get workload back --tenant a --field index
BIX=$OUT
ORDL=$(waitdec $((P + SLACK + 30)) "$GID" "$BIX" " orders run ")
ORD_IX=${ORDL%% *}
GOODL=$(waitdec $((P + SLACK + 5)) "$GID" "$ORD_IX" " made backup ")
say "  $ORDL" | cut -c1-220
say "  $GOODL" | cut -c1-200
say "PASS a held workload that is deleted: no run of its volume is ordered while it retires or after it is gone; a workload that mounts the volume and is not held brings the backups back (held at $GHIX, deleted at $GDIX, retiring with its node stopped for $WAIT s, retired at $GTIX, then $WAIT s: no order from the hold on; workload back, not held, mounted it at $BIX, a run ordered at $ORD_IX and good at ${GOODL%% *})"

# ======================================================================================
step "B.5 The audit scan"
nx any audit
[ "$CODE" = 0 ] || fail "the audit scan did not end clean: $OUT"
lacks "C0102" "the audit scan"
grep -F 'a trigger was missed' "$D.out" && fail "the server logged a decision of the audit scan"
nx 0 status --field audit_decisions
AD=$OUT
nx 0 status --field undeclared_reads
UR=$OUT
[ "$AD" = 0 ] && [ "$UR" = 0 ] || fail "status: audit_decisions $AD, undeclared_reads $UR"
say "PASS the audit scan decided nothing: audit_decisions $AD, undeclared_reads $UR"
grep -i 'panic' "$D.err" "$D.out" && fail "the server panicked"
stop
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"
PASSED=1
say ""
say "PASS all steps"
