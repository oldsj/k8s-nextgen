#!/usr/bin/env bash
# release-13-shapes.sh: release 13's shapes (plans/release-13.md, slice S0). Release 13 lands its
# whole seed and node protocol 17's schema first: a volume's backup_every and backup_keep take new
# defaults, 1h and 336, a change the release compiler now carries forward with stored objects
# keeping their values (decision 15); volume_backup gains newest_set; R0119 is declared and
# R0113's help reworded; controller:backups and controller:diagnoses change their declarations;
# and in protocol 17 a backup order and a node's report of a run gain a set's identifier. Nothing
# fills newest_set, R0119 or the set yet.
#
#   scripts/release-13-shapes.sh
#   NEXTGEN=/path/to/nextgen scripts/release-13-shapes.sh   # a prebuilt binary
#   NEXTGEN_R12=/path/to/release-12 scripts/release-13-shapes.sh
#   R12_REF=COMMIT scripts/release-13-shapes.sh             # release 12 built from COMMIT
#   SHAPES_CARRY=0 scripts/release-13-shapes.sh             # without carry-forward.sh in step 3
#
# Everything runs on this machine: servers on loopback and a fake node. No machine is used.
#
# Step 1: the pins. Step 2: a fresh store, and a volume declared with no period. Step 3: a release
# 12 store, made by release 12 built from this repository's history (its newest commit: the parent
# of the commit that raised the release to 13, or HEAD while no commit has; R12_REF a commit;
# NEXTGEN_R12 a binary), with three pinned volumes, two with no period and one that declares its
# own, each mounted by a workload, a workload that calls another, a job that is done, a workload
# with declared files, a held workload, a route on a gateway of the fake node's, and a backup
# target, so that two volumes have a volume_backup record of a run the fake node answered and the
# third a run it never answers, whose order stays in the node's set; and a fake node of this
# binary held to protocol 16 that records every frame it is sent:
# release-plan on a copy, then the raise at the same address; what each volume and volume_backup
# reads, the instances and the fake node's through the raise; scripts/carry-forward.sh with the
# same two binaries. Step 4: the unchanged declaration planned again on the carried store. Step 5:
# the frames release 13 sent the fake node held to 16 after the raise, against those release 12
# sends a fake node at 16 on a copy of the node's directory when it reopens a copy of the same
# stopped store, compared byte for byte. Step 6: no undeclared read.
#
# It needs bash 3.2, python3 and git, prints each step's result, and on any failure prints the
# step and exits 1. Every server runs with the test hooks, and an undeclared read by a
# controller fails the script.
#
# What it relies on from nextgen:
#   - `debug seed --check` and `debug protocol --check` print "ok HASH"; `debug protocol --newest`;
#   - a server's start on an older store prints "release N brings this store forward from
#     cluster version M, in one finalize entry", the plan's lines, then "finalize written";
#     `debug release-plan --dir COPY` prints the same plan as "would bring", and a last line;
#   - plan's lines "+ KIND NAME (new)" and "~ KIND NAME", each field under it as
#     "    NAME (field N) = VALUE" or "= OLD -> NEW", with "(default)" when the default filled it;
#   - `get KIND NAME --field F`, `status --field` cluster_version, last, failed_entries,
#     undeclared_reads; `log read --dir D`; `secret set NAME KEY=@FILE`;
#   - the fake node's `--protocol LO-HI`, its log line "welcomed SESSION", its state file
#     DIR/instances.json, its default answer to a backup order (done) and DIR/backup-script's
#     "nothing" (no answer), and its hidden
#     `--test-frames FILE`, which writes every frame it is sent as it came, one JSON payload a
#     line (NEXTGEN_TEST_HOOKS=1).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOP=$(cd "$ROOT/../.." && pwd)
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$ROOT/internal/release/release.go") # this tree's release
# This script tests release 13's own raise and shapes, so on a later release it says so and
# stops. Run it at release 13's last commit to see it again.
if [ "$RA" != 13 ]; then
	printf 'SKIP release-13-shapes.sh: this tree is release %s, and the script tests release 13 itself; run it at release 13'"'"'s last commit\n' "$RA"
	exit 0
fi
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-13-shapes.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
TOK=$WORK/tokens
D=$WORK/main A=$WORK/agent
NODE=fake-a
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 TOKEN_owner=""
SCRIPT="web=listen:8080,api=listen:8080,filed=listen:8080,held=listen:8080,logger=listen:8080,spooler=listen:8080,done=exit:0"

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
	for p in $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

# start DIR [BINARY [ADDRESS]]: a server on DIR's store (made at the first start), on ADDRESS
# when given, so that a fake node already running finds it again.
start() {
	local dir=$1 bin=${2:-$BIN} listen=${3:-127.0.0.1:0} i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --listen "$listen" --tokens "$TOK" --secret-key "$dir.secrets.key" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	until [ -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s: $(tail -3 "$dir.err")"
		sleep 0.1
	done
}
stop() {
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
# nx WANT ARGS...: nextgen ARGS against $D with the owner's token, exiting WANT (or any).
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "${CLI:-$BIN}" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
fig() { nx 0 status --field "$1"; say "$OUT"; }
# inlog SECS FILE TEXT: until FILE holds a line with TEXT.
inlog() {
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2")"
		sleep 0.2
	done
}
# pinged WHO [FILE]: until the fake node's latest session in FILE (frames.log) has had a ping, so
# that the frames compared in step 5 include a keepalive (one every 5 s).
pinged() {
	local end=$((SECONDS + 15)) f=${2:-$WORK/frames.log}
	until [ "$(awk '/^\{"welcome"/{ p = 0 } /^\{"ping"/{ p++ } END { print p + 0 }' "$f" 2>/dev/null)" -ge 1 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the fake node had no ping from $1 in 15 s: $(tail -c 300 "$f")"
		sleep 0.2
	done
}
py() { python3 -I "$WORK/shapes.py" "$@"; }
entries_of() { "$BIN" log read --dir "$1" --from 1 | grep '"entry":' | sed 's/"term":[0-9]*,//'; }
tree_sum() { (cd "$1" && find . -type f | LC_ALL=C sort | xargs shasum -a 256) | shasum -a 256; }
# backup_of VOLUME FIELD...: each field of the volume's backup fields, then of its volume_backup
# record, as `get` prints them, one a line as FIELD=VALUE.
backup_of() {
	local v=$1 f
	shift
	for f in backup_every backup_keep; do
		nx 0 get volume "$v" --tenant a --field "$f"
		say "volume.$f=$OUT"
	done
	for f in "$@"; do
		nx 0 get volume_backup "$v" --tenant a --field "$f"
		say "volume_backup.$f=$OUT"
	done
}

cat >"$WORK/shapes.py" <<'PY'
import json, os, re, sys

cmd, args = sys.argv[1], sys.argv[2:]

def out(*changes):
    print(json.dumps({"changes": list(changes)}))

def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}

W = {"image": "docker.io/library/busybox:1.37", "user": "1000", "ports": [{"port": 8080}]}

if cmd == "tenant":  # tenant NAME
    out(put("tenant", args[0], {"description": "made by scripts/release-13-shapes.sh"}))
elif cmd == "edge":  # edge NODE: a domain whose certificate is never issued, and a gateway on NODE (root)
    out(put("domain", "cf", {"domain": "cf.example.com", "dns": "rfc2136", "credential": "tsig", "dns_server": "127.0.0.1:1",
                             "dns_key_name": "k", "directory": "https://127.0.0.1:1/directory"}),
        put("gateway", "home", {"node": args[0], "address": "192.0.2.10"}))
elif cmd == "target":  # target: the backup target (root), at an address nothing serves; the fake node answers runs itself
    out(put("backup_target", "default", {"address": "https://backup.example.com/nextgen", "credential": "backup-target"}))
elif cmd == "apps":  # apps: what a release 12 store holds in tenant a. data declares no period; logs declares its own.
    out(put("volume", "data", {"class": "pinned", "size": "64Mi"}),
        put("volume", "logs", {"class": "pinned", "size": "64Mi", "backup_every": "6h", "backup_keep": 7}),
        put("workload", "web", dict(W, env={"MODE": "one"}, secrets=[{"secret": "app", "path": "/run/secrets/app"}],
                                    mounts=[{"volume": "data", "path": "/data"}])),
        put("workload", "api", dict(W, calls=["web"])),
        put("workload", "logger", dict(W, mounts=[{"volume": "logs", "path": "/logs"}])),
        put("workload", "done", {"image": "docker.io/library/busybox:1.37", "user": "1000", "lifecycle": "job"}),
        put("workload", "filed", dict(W, files=[{"path": "/etc/app/conf", "text": "key = value\n", "mode": "0440"},
                                                {"path": "/etc/app/blob", "base64": "AAECAwQFBgc="}])),
        put("workload", "held", dict(W, hold="recovering")),
        put("route", "web", {"host": "web.cf.example.com", "to": "web", "port": 8080, "who": "public", "gateway": "home"}))
elif cmd == "volume":  # volume NAME: a pinned volume that declares no period
    out(put("volume", args[0], {"class": "pinned", "size": "64Mi"}))
elif cmd == "spool":  # spool: a volume that declares no period, and a workload that mounts it (tenant a)
    out(put("volume", "spool", {"class": "pinned", "size": "64Mi"}),
        put("workload", "spooler", dict(W, mounts=[{"volume": "spool", "path": "/spool"}])))
elif cmd == "assigned":  # assigned FILE: the fake node's running instances, each with its assignment
    d = json.load(open(args[0]))
    for r in sorted(d.get("instances") or [], key=lambda r: r["assignment"]["name"]):
        if r.get("stopped_at") is None:
            print(r["assignment"]["name"], r["assignment"]["instance"], r["assignment"]["generation"], r.get("start"),
                  json.dumps(r["assignment"], sort_keys=True))
elif cmd == "mtime":  # mtime FILE: its modification time in ns, 0 when absent
    print(os.stat(args[0]).st_mtime_ns if os.path.exists(args[0]) else 0)
elif cmd == "ordered":  # ordered FILE: "yes" when the last set in FILE orders a backup or a restore, else "no"
    last = ""
    for raw in open(args[0]):
        if raw.startswith('{"assign"'):
            last = raw
    print("yes" if '"backup":{' in last or '"restore":{' in last else "no")
elif cmd == "fieldlines":  # fieldlines: from a plan on stdin, each object written (its op, kind and
    # name, without its identity) and each field line under it; an object unchanged is left out
    for line in sys.stdin.read().splitlines():
        if re.match(r'^[+~-] \S+ \S+', line):
            print(" ".join(line.split(" ")[:3]))
        elif re.match(r'^    \S+ \(field \d+\)( = |: )', line):
            print(line)
elif cmd == "frames":  # frames CONTROL FILE: release 12 reopened on a copy of its stopped store
    # (CONTROL's first session) against release 13's first session in FILE, byte for byte.
    def sessions_of(path):
        sessions, before = [], 0
        for raw in open(path, "rb"):
            raw = raw.rstrip(b"\n")
            k = next(iter(json.loads(raw)))
            if k == "welcome":
                sessions.append({"cv": json.loads(raw)["welcome"]["cluster_version"], "frames": []})
            if not sessions:
                before += 1
                continue
            sessions[-1]["frames"].append((k, raw.decode()))
        return sessions, before
    ctl, _ = sessions_of(args[0])
    sessions, before = sessions_of(args[1])
    # What differs between two sessions by design, at the head of a frame: the session number,
    # a set's version within its session, a report's sequence number in its ack, a ping's tick,
    # and the welcome's cluster version. Each is masked where the layout puts it; a frame whose
    # layout is not the one expected fails, so nothing is masked by accident.
    heads = {
        "welcome": (r'^\{"welcome":\{"session":\{"gen":\d+,"term":\d+,"n":\d+\}', '{"welcome":{"session":S'),
        "assign": (r'^\{"assign":\{"session":\{"gen":\d+,"term":\d+,"n":\d+\},"version":\d+,', '{"assign":{"session":S,"version":V,'),
        "ack": (r'^\{"ack":\{"session":\{"gen":\d+,"term":\d+,"n":\d+\},"seq":\d+,', '{"ack":{"session":S,"seq":Q,'),
        "ping": (r'^\{"ping":\{"tick":\d+\}\}$', '{"ping":{"tick":T}}'),
    }
    def mask(k, s):
        if k in heads:
            m, n = re.subn(heads[k][0], heads[k][1], s)
            if n != 1:
                sys.exit("frames: a %s frame of another layout: %s" % (k, s[:200]))
            s = m
        if k == "welcome":
            m, n = re.subn(r',"cluster_version":\d+,', ',"cluster_version":C,', s)
            if n != 1:
                sys.exit("frames: a welcome without one cluster_version: %s" % s[:200])
            s = m
        return s
    r12 = [s for s in ctl if s["cv"] == 12]
    r13 = [s for s in sessions if s["cv"] == 13]
    if not r12 or not r13:
        sys.exit("frames: want a session with release 12 reopened and one with release 13, have cluster versions %s and %s" % (
            [s["cv"] for s in ctl], [s["cv"] for s in sessions]))
    a, b = r12[0]["frames"], r13[0]["frames"]
    # Release 12 before its stop, for the record only: a restart alone can change its set.
    pre = [mask(k, s) for k, s in ([x for x in sessions if x["cv"] == 12] or [{"frames": []}])[-1]["frames"] if k == "assign"]
    ma = [(k, mask(k, s)) for k, s in a]
    mb = [(k, mask(k, s)) for k, s in b]
    seen = set(s for _, s in ma)
    bad = [s for _, s in mb if s not in seen]
    for _, s in b:
        if '"set":' in s:
            bad.append("a frame of release 13 holds set: %s" % s[:200])
    wa = [s for k, s in ma if k == "welcome"]
    wb = [s for k, s in mb if k == "welcome"]
    sa = [s for k, s in ma if k == "assign"]
    sb = [s for k, s in mb if k == "assign"]
    if wa != wb[:1] or len(wb) != 1:
        bad.append("the welcomes differ: %s / %s" % (wa, wb))
    if not sa or not sb or sa[-1] != sb[-1] or sb[0] != sa[-1]:
        bad.append("release 13's sets are not release 12's last set, byte for byte")
    if not sb or '"backup":{"run":' not in sb[-1]:
        bad.append("release 13's last set holds no backup order to compare")
    for name, fs in (("release 12", a), ("release 13", b)):
        for k in ("assign", "ack", "ping"):
            if not any(x == k for x, _ in fs):
                bad.append("%s's session has no %s frame to compare" % (name, k))
    if '"protocol":16,' not in a[0][1] or '"protocol":16,' not in b[0][1]:
        bad.append("a session is not at protocol 16: %s / %s" % (a[0][1][:200], b[0][1][:200]))
    count = lambda fs: ", ".join("%d %s" % (sum(1 for k, _ in fs if k == x), x) for x in sorted(set(k for k, _ in fs)))
    print("release 12 reopened on a copy: %d frames (%s); release 13 after the raise: %d frames (%s); the last set %d bytes; %d frames before the first welcome; release 12's last set before its stop is %s" % (
        len(a), count(a), len(b), count(b), len(sa[-1]) if sa else 0, before,
        "the same bytes" if pre and sb and pre[-1] == sb[0] else "not the same bytes (a restart alone can change it)"))
    for x in bad:
        print("DIFFERS " + x[:600])
    sys.exit(1 if bad else 0)
else:
    sys.exit("shapes.py: unknown command " + cmd)
PY

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), release $RA"

# ======================================================================================
step "1 The pins"
# Release 12's seed and protocol versions 10 to 16. Release 12 is taken by an install that kept
# its store, so none of these moves (plans/release-13.md, "Build log: S0").
OLD_PINS="seed 12 sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
protocol 10 sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28
protocol 11 sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679
protocol 12 sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b
protocol 13 sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6
protocol 14 sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a
protocol 15 sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d
protocol 16 sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92"
pin_of() { # pin_of seed|protocol N: the tree's pin
	local f=$ROOT/internal/kinds/release.go
	[ "$1" = protocol ] && f=$ROOT/internal/nodeproto/check.go
	sed -n "s/^	$2: \"\(sha256:[0-9a-f]*\)\",.*\$/\1/p" "$f"
}
say "$OLD_PINS" | while read -r what n want; do
	got=$(pin_of "$what" "$n")
	[ "$got" = "$want" ] || { say "FAIL: the $what pin of $n moved: $got, was $want" >&2; exit 1; }
done || fail "an earlier pin moved"
SEED=$("$BIN" debug seed --check) || fail "debug seed --check: $SEED"
[ "$SEED" = "ok $(pin_of seed "$RA")" ] || fail "debug seed --check printed \"$SEED\", and release $RA's pin is $(pin_of seed "$RA")"
PMAX=$("$BIN" debug protocol --newest)
PROTO=$("$BIN" debug protocol --check) || fail "debug protocol --check: $PROTO"
[ "$PROTO" = "ok $(pin_of protocol "$PMAX")" ] || fail "debug protocol --check printed \"$PROTO\", and version $PMAX's pin is $(pin_of protocol "$PMAX")"
[ "$PMAX" = 17 ] || fail "this tree is release $RA at protocol $PMAX, want release 13 at protocol 17"
say "release $RA seed:      ${SEED#ok }"
say "protocol $PMAX schema: ${PROTO#ok }"
say "release 12 seed and protocol 10 to 16, each as it was:"
say "$OLD_PINS" | sed 's/^/    /'
say "PASS pins: release 13's seed and protocol 17's schema are their pins; release 12's seed and protocol versions 10 to 16 are what they were"

# ======================================================================================
step "2 A fresh store"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
start "$D"
[ "$(fig cluster_version)" = "$RA" ] || fail "a fresh store has cluster version $(fig cluster_version), want $RA"
[ "$(fig failed_entries)" = 0 ] || fail "failed entries on a fresh store: $(fig failed_entries)"
py tenant a >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant root
py volume plain >"$WORK/c.json"
nx 0 plan -f "$WORK/c.json" --tenant a
say "$OUT" | py fieldlines >"$WORK/fresh.plan"
grep -qx '    backup_every (field [0-9]*) = 3600000    (default)' "$WORK/fresh.plan" || fail "the plan of a volume with no period does not show backup_every 3600000 (1h) as a default: $(cat "$WORK/fresh.plan")"
grep -qx '    backup_keep (field [0-9]*) = 336    (default)' "$WORK/fresh.plan" || fail "the plan of a volume with no period does not show backup_keep 336 as a default: $(cat "$WORK/fresh.plan")"
grep -E '^    backup_(every|keep) ' "$WORK/fresh.plan" | sed 's/^/  plan:/'
nx 0 apply -f "$WORK/c.json" --tenant a
nx 0 get volume plain --tenant a --field backup_every
[ "$OUT" = 3600000 ] || fail "volume plain reads backup_every $OUT, want 3600000 (1h)"
nx 0 get volume plain --tenant a --field backup_keep
[ "$OUT" = 336 ] || fail "volume plain reads backup_keep $OUT, want 336"
say "PASS a release 13 server starts on a fresh store; a volume declared with no period reads every 1h, keep 336, and its plan marks both as defaults (cluster version $RA, seed ${SEED#ok }, no failed entry; backup_every 3600000 ms and backup_keep 336, each \"(default)\" in the plan and read back after the apply)"
UNDECLARED_FRESH=$(fig undeclared_reads)
stop

# ======================================================================================
step "3 A release 12 store, carried forward"
# release_ref N: the newest commit of release N: the parent of the oldest commit that raised the
# release to N+1, or HEAD when HEAD is release N (this slice, uncommitted on release 12's tree).
release_ref() {
	local up rel=experiments/first-build/internal/release/release.go
	up=$(cd "$TOP" && git log --reverse --format=%H -S"const Version = $(($1 + 1))" -- "$rel" 2>/dev/null | head -1)
	if [ -n "$up" ]; then
		say "$up^"
	elif (cd "$TOP" && git show "HEAD:$rel" 2>/dev/null) | grep -q "^const Version = $1\$"; then
		say HEAD
	fi
}
# old_release N: a release N binary, built from its newest commit unless NEXTGEN_RN names one.
old_release() {
	local n=$1 ref bin src
	eval "bin=\${NEXTGEN_R$n:-}"
	[ -n "$bin" ] && { say "$bin"; return 0; }
	eval "ref=\${R${n}_REF:-}"
	[ -n "$ref" ] || ref=$(release_ref "$n")
	[ -n "$ref" ] || return 1
	src=$WORK/r${n}src
	mkdir -p "$src"
	(cd "$TOP" && git archive "$ref" experiments/first-build) 2>"$WORK/r$n.err" | tar -x -C "$src" 2>>"$WORK/r$n.err" || return 1
	grep -q "^const Version = $n\$" "$src/experiments/first-build/internal/release/release.go" || { echo "commit $ref is not release $n" >>"$WORK/r$n.err"; return 1; }
	(cd "$src/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-r$n" ./cmd/nextgen) >>"$WORK/r$n.err" 2>&1 || return 1
	rm -rf "$src"
	(cd "$TOP" && git rev-parse --short "$ref") >"$WORK/r$n.ref"
	say "$WORK/nextgen-r$n"
}
OLD=$(old_release 12) || fail "release 12 could not be built: $(tail -2 "$WORK/r12.err"); set NEXTGEN_R12 to a release 12 binary"
say "release 12: ${NEXTGEN_R12:-built from commit $(cat "$WORK/r12.ref")}"
"$OLD" debug seed --check | grep -qx "ok $(say "$OLD_PINS" | sed -n 's/^seed 12 //p')" || fail "the release 12 binary's seed is not release 12's pin: $("$OLD" debug seed --check 2>&1)"
O=$WORK/r12
DMAIN=$D D=$O CLI=$OLD
start "$O" "$OLD"
[ "$(fig cluster_version)" = 12 ] || fail "release 12's store has cluster version $(fig cluster_version)"
py tenant a >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant root
nx 0 secret set app --tenant a <<<"not-a-real-secret"
nx 0 secret set tsig --tenant root <<<"bm90LWEtcmVhbC10c2lnLWtleQ=="
(
	umask 077
	printf 'nextgen' >"$WORK/cred.user"
	printf 'not-a-real-password' >"$WORK/cred.pass"
)
nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
rm -f "$WORK/cred.user" "$WORK/cred.pass"
py edge "$NODE" >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant root
py target >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant root
py apps >"$WORK/apps.json"
nx 0 apply -f "$WORK/apps.json" --tenant a
# The fake node is this tree's binary held to version 16, so it decodes every field protocol 17
# adds; it writes every frame it is sent, as it came, to frames.log (step 5). It answers each
# backup order done, with a new backup that the "target" lists.
mkdir -p "$A"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$O/nextgen.addr")" --node "$NODE" --dir "$A" \
	--script "$SCRIPT" --protocol 10-16 --test-frames "$WORK/frames.log" >>"$WORK/fake.log" 2>&1 &
NPID=$!
inlog 30 "$WORK/fake.log" "welcomed "
end=$((SECONDS + 30))
until [ "$(py assigned "$A/instances.json" 2>/dev/null | grep -cE '^(api|filed|logger|web)/0 ')" = 4 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node at 16 does not run api, filed, logger and web after 30 s: $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
# Each volume's first run: ordered once its node reports it made, answered done by the fake node,
# recorded in its volume_backup; then its order leaves the node's set.
end=$((SECONDS + 60))
for v in data logs; do
	until nx any get volume_backup "$v" --tenant a --field newest && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "volume $v has no recorded backup under release 12 after 60 s: $OUT; $(tail -3 "$WORK/fake.log")"
		sleep 0.2
	done
done
until [ "$(py ordered "$WORK/frames.log")" = no ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node's set still orders a backup 60 s after the first ones: $(tail -c 300 "$WORK/frames.log")"
	sleep 0.2
done
# A third volume's first run, which the fake node never answers: its order is in the node's set
# through the stop, the raise and step 5, so the frames compared there carry a backup order.
printf 'nothing\n' >"$A/backup-script"
py spool >"$WORK/spool.json"
nx 0 apply -f "$WORK/spool.json" --tenant a
end=$((SECONDS + 60))
until [ "$(py assigned "$A/instances.json" 2>/dev/null | grep -c '^spooler/0 ')" = 1 ] && nx any get volume_backup spool --tenant a --field run &&
	[ "$CODE" = 0 ] && [ -n "$OUT" ] && [ "$(py ordered "$WORK/frames.log")" = yes ]; do
	[ "$SECONDS" -ge "$end" ] && fail "volume spool's run is not ordered under release 12 after 60 s: $OUT; $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
sleep 4 # the instances report ready, the job is done, and the store is quiet
pinged "release 12"
nx 0 list instance --tenant a
I0=$OUT
py assigned "$A/instances.json" >"$WORK/assigned.r12"
RECFIELDS="newest newest_at listed run run_at failures last_error made_from"
VOLS="data logs spool"
for v in $VOLS; do backup_of "$v" $RECFIELDS >"$WORK/backup.r12.$v"; done
WELCOMED=$(grep -c 'welcomed ' "$WORK/fake.log")
OADDR=$(cat "$O/nextgen.addr") # the raise listens here again, so the fake node finds it
stop
# Step 5's control: the stopped store, its secret key and the node's directory, copied as they are
# now, for release 12 to reopen after the raise.
cp -Rp "$O" "$WORK/r12ctl" && cp -p "$O.secrets.key" "$WORK/r12ctl.secrets.key" && cp -Rp "$A" "$WORK/agent.ctl" ||
	fail "the copies of the stopped store and the node's directory for step 5"
E0=$(entries_of "$O")
say "under release 12: $(say "$E0" | grep -c .) store entries; the fake node at 16 runs $(cut -d' ' -f1 "$WORK/assigned.r12" | tr '\n' ' ')"
for v in $VOLS; do say "  volume $v under release 12: $(grep -E '^volume\.|^volume_backup\.(newest|listed|run)=' "$WORK/backup.r12.$v" | cut -c1-90 | paste -sd' ' -)"; done

# release-plan on a copy of the stopped store: the plan, and nothing written.
H0=$(tree_sum "$O")
cp -Rp "$O" "$O.copy"
C0=$(entries_of "$O.copy")
"$BIN" debug release-plan --dir "$O.copy" >"$WORK/plan.out" 2>&1
PCODE=$?
[ "$PCODE" = 0 ] || fail "debug release-plan on a copy of the release 12 store exited $PCODE: $(cat "$WORK/plan.out")"
[ "$(entries_of "$O.copy")" = "$C0" ] || fail "debug release-plan changed the copy's store entries"
[ "$("$BIN" log read --dir "$O.copy" --from 1 | grep -c '"type":"finalize"')" = 0 ] || fail "debug release-plan wrote a finalize entry to the copy"
[ "$(tree_sum "$O")" = "$H0" ] || fail "debug release-plan on a copy touched the store's own directory"
rm -rf "$O.copy"

# The raise. The fake node, still running, reconnects to release 13.
CLI=$BIN
n0=$(wc -l <"$O.out")
M0=$(py mtime "$A/instances.json")
start "$O" "$BIN" "$OADDR"
inlog 10 "$O.out" "release $RA brings this store forward from cluster version 12, in one finalize entry"
inlog 10 "$O.out" "finalize written at index "
tail -n +$((n0 + 1)) "$O.out" | sed -En '/brings this store forward/,/finalize written/p' >"$WORK/raise.txt"
FIN=$(sed -n 's/.*finalize written at index [0-9][0-9]*\.\([0-9][0-9]*\):.*/\1/p' "$WORK/raise.txt" | head -1) # GEN.I
grep -E '^  |^release ' "$WORK/raise.txt" >"$WORK/said.server"
sed '$d' "$WORK/plan.out" | sed 's/ would bring this store forward / brings this store forward /; s/; nothing is written here\. The plan:$/. The plan:/' >"$WORK/said.plan"
cmp -s "$WORK/said.plan" "$WORK/said.server" || fail "release-plan's plan is not the one the server printed: $(diff "$WORK/said.plan" "$WORK/said.server" | head -8)"
say "the release $RA server, on release 12's store, printed:"
sed 's/^/    /' "$WORK/said.server"
for want in "~ backup_every (field 5): its default changes from 24h to 1h; objects keep their values" \
	"~ backup_keep (field 6): its default changes from 14 to 336; objects keep their values" \
	"+ newest_set (field " "~ diagnosis R0113: reworded" "+ diagnosis R0119" \
	"~ controller backups:" "~ controller diagnoses:" "diagnoses: + R0119" "cluster version 12 -> $RA"; do
	grep -qF -- "$want" "$WORK/said.server" || fail "the server's plan of the raise lacks \"$want\""
done
grep -q 'error\[' "$WORK/said.server" && fail "the server's plan of the raise refuses a change: $(grep 'error\[' "$WORK/said.server" | head -3)"
grep -qE '^  \+ kind |\(new\)' "$WORK/said.server" && fail "the server's plan of the raise adds a kind: $(grep -E '^  \+ kind |\(new\)' "$WORK/said.server" | head -3)"
[ "$("$BIN" log read --dir "$O" --from 1 | grep -c '"type":"finalize"')" = 1 ] || fail "not one finalize entry after the raise"
E1=$(entries_of "$O")
[ "$(say "$E1" | head -n "$(say "$E0" | grep -c .)")" = "$E0" ] || fail "the store entries before the finalize entry changed"
[ "$(fig cluster_version)" = "$RA" ] || fail "cluster version after the raise: $(fig cluster_version)"
[ "$(fig failed_entries)" = 0 ] || fail "failed entries after the raise: $(fig failed_entries)"
# Every volume reads the backup fields it read, and every volume_backup the same record with
# newest_set empty.
check_backups() { # check_backups WHEN
	local v
	for v in $VOLS; do
		backup_of "$v" $RECFIELDS >"$WORK/backup.r13.$v"
		cmp -s "$WORK/backup.r12.$v" "$WORK/backup.r13.$v" || fail "volume $v's backup fields or record changed $1: $(diff "$WORK/backup.r12.$v" "$WORK/backup.r13.$v" | head -6 | cut -c1-200)"
		nx 0 get volume_backup "$v" --tenant a --field newest_set
		[ -z "$OUT" ] || fail "volume_backup $v reads newest_set \"$OUT\" $1, want empty"
	done
}
check_backups "through the raise"
# The fake node reconnects and is sent its set by release 13.
end=$((SECONDS + 60))
until [ "$(grep -c 'welcomed ' "$WORK/fake.log")" -gt "$WELCOMED" ] && [ "$(py mtime "$A/instances.json")" -gt "$M0" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node did not reconnect to release $RA and take its set within 60 s: $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
sleep 3
pinged "release 13"
nx 0 list instance --tenant a
[ "$OUT" = "$I0" ] || fail "the instances in a changed through the raise: $OUT, were $I0"
py assigned "$A/instances.json" >"$WORK/assigned.r13"
cmp -s "$WORK/assigned.r12" "$WORK/assigned.r13" || fail "the fake node's instances or assignments changed through the raise: $(diff "$WORK/assigned.r12" "$WORK/assigned.r13" | head -6 | cut -c1-300)"
check_backups "after the fake node at 16 reconnected"
UNDECLARED_CARRIED=$(fig undeclared_reads)
CF=""
if [ "${SHAPES_CARRY:-1}" = 1 ]; then
	# carry-forward.sh, with the same two binaries: every object, decision and history read the
	# same; the controllers' declarations a fresh store's; no instance started again; the old
	# release refuses the store.
	(cd "$ROOT" && OLD_BIN=$OLD OLD_RELEASE=12 NEW_BIN=$BIN NEW_RELEASE=$RA bash scripts/carry-forward.sh --expect carried) >"$WORK/carry-forward.log" 2>&1 ||
		fail "scripts/carry-forward.sh --expect carried: $(grep '^FAIL' "$WORK/carry-forward.log" | head -5)"
	CF="; scripts/carry-forward.sh --expect carried with the same binaries: $(grep -c '^PASS F' "$WORK/carry-forward.log") checks passed, among them $(grep -c '^PASS F.5' "$WORK/carry-forward.log") that no instance is started again"
	say "  scripts/carry-forward.sh: $(tail -1 "$WORK/carry-forward.log")"
	grep '^    ADDED' "$WORK/carry-forward.log" | sort -u | sed 's/^    /  carry-forward.sh: /'
fi
say "PASS a release 12 store is carried forward in one finalize entry: every volume reads the backup_every and backup_keep it read before, every volume_backup reads newest_set empty, and no instance is started again (volumes data and spool, which declared no period, 86400000 ms and 14; volume logs, which declared its own, 21600000 ms and 7; each volume_backup's newest, newest_at, listed, run, run_at, failures, last_error and made_from the same, data's and logs' of a run done and spool's of a run in flight, through the raise and after the fake node at 16 reconnected; the instance list and the fake node's instances, each with its identity, generation, start time and assignment, the same byte for byte; the $(say "$E0" | grep -c .) entries before it unchanged, cluster version $RA, no failed entry$CF)"

# ======================================================================================
step "4 The unchanged declaration, planned again on the carried store"
nx 0 status --field last
B4=$OUT
: >"$WORK/again.plan" && : >"$WORK/again.want"
for f in apps spool; do
	v=data
	[ "$f" = spool ] && v=spool
	nx 0 plan -f "$WORK/$f.json" --tenant a
	say "$OUT" | py fieldlines >>"$WORK/again.plan"
	printf '%s\n' "~ volume $v" "    backup_every (field 5): 86400000 -> 3600000    (default)" "    backup_keep (field 6): 14 -> 336    (default)" >>"$WORK/again.want"
done
say "  the plans' objects and fields, of $WORK/apps.json then $WORK/spool.json:" | sed "s|$WORK/||g"
sed 's/^/    /' "$WORK/again.plan"
cmp -s "$WORK/again.want" "$WORK/again.plan" || fail "the unchanged declarations' plans on the carried store are not the two defaults of volumes data and spool and nothing else: $(diff "$WORK/again.want" "$WORK/again.plan" | head -8)"
nx 0 status --field last
[ "$OUT" = "$B4" ] || fail "plan moved the store's index from $B4 to $OUT"
say "PASS on the carried store, the unchanged declaration planned again shows backup_every 24h to 1h and backup_keep 14 to 336, each marked a default, and nothing else (volumes data and spool, which declared no period: 86400000 -> 3600000 ms and 14 -> 336, each \"(default)\"; volume logs, which declared 6h and 7, and every workload and the route unchanged; the index staying $B4, $((B4 - ${FIN:-0})) entries after the finalize entry at ${FIN:-unknown}, with the fake node at 16 connected and the controllers at rest)"
say "PASS nextgen debug release-plan on a copy of the release 12 store prints the plan the server then prints, and writes no entry ($(grep -c . "$WORK/said.server") lines, line for line; the copy's $(say "$C0" | grep -c .) entries unchanged, no finalize entry; the store's own directory untouched)"
kill -TERM "$NPID" 2>/dev/null
wait "$NPID" 2>/dev/null
NPID=""
stop
D=$DMAIN

# ======================================================================================
step "5 What a fake node held to version 16 is sent, before and after the raise"
# The control: release 12 reopens the copy of its stopped store, made in step 3, and a fake node at
# 16 on the copy of the node's directory, as it was at the stop, takes its sets. A restart alone
# can change a set (a grant enrolled at the next start), so what release 13 sent after the raise
# is held against this, not against release 12 before its stop.
D=$WORK/r12ctl CLI=$OLD
start "$WORK/r12ctl" "$OLD"
[ "$(fig cluster_version)" = 12 ] || fail "release 12 reopened its copy at cluster version $(fig cluster_version)"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$WORK/r12ctl/nextgen.addr")" --node "$NODE" --dir "$WORK/agent.ctl" \
	--script "$SCRIPT" --protocol 10-16 --test-frames "$WORK/frames.ctl" >>"$WORK/fake.ctl.log" 2>&1 &
NPID=$!
inlog 30 "$WORK/fake.ctl.log" "welcomed "
end=$((SECONDS + 30))
until grep -q '^{"assign"' "$WORK/frames.ctl" 2>/dev/null; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node at 16 had no set from release 12 reopened in 30 s: $(tail -3 "$WORK/fake.ctl.log")"
	sleep 0.2
done
sleep 4 # as long as release 12's own session ran before its stop, once its instances ran
pinged "release 12 reopened" "$WORK/frames.ctl"
kill -TERM "$NPID" 2>/dev/null
wait "$NPID" 2>/dev/null
NPID=""
stop
D=$DMAIN CLI=$BIN
python3 -I "$WORK/shapes.py" frames "$WORK/frames.ctl" "$WORK/frames.log" >"$WORK/frames.out" 2>&1 || fail "the frames differ: $(head -6 "$WORK/frames.out")"
say "  $(head -1 "$WORK/frames.out")"
say "PASS a fake node held to version 16 is sent, byte for byte, the frames a release 12 control plane sends it (release 12 reopened on a copy of the same stopped store, with a fake node at 16 on a copy of the node's directory at the stop, against release 13 after the raise: every frame release 13 sent it is the same bytes as one release 12 sent, its session number, a set's version, an ack's sequence number, a ping's tick and the welcome's cluster version, 12 then 13, aside; release 13's sets are release 12's last set, which orders volume spool's run in flight; no set)"

# ======================================================================================
step "6 Undeclared reads"
[ "$UNDECLARED_CARRIED" = 0 ] || fail "undeclared reads on the carried store: $UNDECLARED_CARRIED"
[ "$UNDECLARED_FRESH" = 0 ] || fail "undeclared reads on the fresh store: $UNDECLARED_FRESH"
say "PASS status reads undeclared_reads 0 (the carried store, with a backup target, once the fake node at 16 had taken its set from release 13; the fresh store, after step 2)"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"

PASSED=1
say ""
say "PASS all steps"
