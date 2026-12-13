#!/usr/bin/env bash
# release-12-shapes.sh: release 12's shapes (plans/release-12.md, slice S0). Release 12 lands its
# whole seed and node protocol 16's schema first: a workload's cut_off, what a node's session
# records for the path between nodes (mesh_key, mesh_endpoint), R0118 and R0117's reworded help,
# the two changed controller declarations, and in protocol 16 the node's key and endpoint in the
# Hello, its peers, an instance's callers and a backend's readiness on another node. Plan refuses
# cut_off replace-now; nothing fills the rest yet.
#
#   scripts/release-12-shapes.sh
#   NEXTGEN=/path/to/nextgen scripts/release-12-shapes.sh   # a prebuilt binary
#   NEXTGEN_R11=/path/to/release-11 scripts/release-12-shapes.sh
#   R11_REF=COMMIT scripts/release-12-shapes.sh             # release 11 built from COMMIT
#   SHAPES_CARRY=0 scripts/release-12-shapes.sh             # without carry-forward.sh in step 3
#
# Everything runs on this machine: servers on loopback and a fake node. No machine is used.
#
# Step 1: the pins. Step 2: a fresh store. Step 3: a release 11 store, made by release 11 built
# from this repository's history (its newest commit: the parent of the commit that raised the
# release to 12, or HEAD while no commit has; R11_REF a commit; NEXTGEN_R11 a binary), with a
# pinned volume and a workload that mounts it and takes a secret, a workload that calls it, a
# job that is done, a workload with declared files, a held workload and a route on a gateway of
# the fake node's, and a fake node of this binary held to protocol 15 that records every frame it
# is sent: release-plan on a copy, then the raise at the same address; what each workload and
# node_session reads, the instances and the fake node's through the raise; scripts/carry-forward.sh
# with the same two binaries; then the new fields' identities against the fresh store's. Step 4:
# cut_off replace-now refused at plan, with the index unmoved. Step 5: the frames release 12 sent
# the fake node held to 15 after the raise, against those release 11 sends a fake node at 15 on a
# copy of the node's directory when it reopens a copy of the same stopped store, compared byte for
# byte: a restart alone can change a set (a grant enrolled at the next start), so release 11
# before its stop is not the control. Step 6: no undeclared read.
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
#   - plan's refusals "error[CODE] NAME.FIELD: ...", exit 2;
#   - `get KIND NAME --field F`, `get kind K --field fields`, `status --field` cluster_version,
#     last, failed_entries, undeclared_reads; `log read --dir D`;
#   - the fake node's `--protocol LO-HI`, its log line "welcomed SESSION", its state file
#     DIR/instances.json, and its hidden `--test-frames FILE`, which writes every frame it is
#     sent as it came, one JSON payload a line (NEXTGEN_TEST_HOOKS=1).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOP=$(cd "$ROOT/../.." && pwd)
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$ROOT/internal/release/release.go") # this tree's release
# This script tests release 12's own raise and shapes, so on a later release it says so and
# stops. Run it at release 12's last commit to see it again.
if [ "$RA" != 12 ]; then
	printf 'SKIP release-12-shapes.sh: this tree is release %s, and the script tests release 12 itself; run it at release 12'"'"'s last commit\n' "$RA"
	exit 0
fi
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-12-shapes.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
TOK=$WORK/tokens
D=$WORK/main A=$WORK/agent
NODE=fake-a
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 TOKEN_owner="" PLANNED=""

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
# refused FILE TENANT CODE AT WHAT: plan and apply of FILE are refused with CODE at AT (NAME
# or NAME.FIELD), and the store's index does not move. PLANNED is what plan printed.
refused() {
	local b4
	nx 0 status --field last
	b4=$OUT
	nx 2 plan -f "$1" --tenant "$2"
	need "error[$3] $4" "plan of $5"
	PLANNED=$OUT
	say "  $5: $(say "$OUT" | grep -F "error[$3] $4" | head -1 | cut -c1-260)"
	nx any apply -f "$1" --tenant "$2"
	[ "$CODE" != 0 ] || fail "apply of $5 exited 0: $OUT"
	need "error[$3] $4" "apply of $5"
	nx 0 status --field last
	[ "$OUT" = "$b4" ] || fail "$5: the store's index moved from $b4 to $OUT"
}

cat >"$WORK/shapes.py" <<'PY'
import json, os, re, sys

cmd, args = sys.argv[1], sys.argv[2:]

def out(*changes):
    print(json.dumps({"changes": list(changes)}))

def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}

W = {"image": "docker.io/library/busybox:1.37", "user": "1000", "ports": [{"port": 8080}]}
MOUNT = [{"volume": "data", "path": "/data"}]

if cmd == "tenant":  # tenant NAME
    out(put("tenant", args[0], {"description": "made by scripts/release-12-shapes.sh"}))
elif cmd == "edge":  # edge NODE: a domain whose certificate is never issued, and a gateway on NODE (root)
    out(put("domain", "cf", {"domain": "cf.example.com", "dns": "rfc2136", "credential": "tsig", "dns_server": "127.0.0.1:1",
                             "dns_key_name": "k", "directory": "https://127.0.0.1:1/directory"}),
        put("gateway", "home", {"node": args[0], "address": "192.0.2.10"}))
elif cmd == "apps":  # apps: what a release 11 store holds in tenant a
    out(put("volume", "data", {"class": "pinned", "size": "64Mi"}),
        put("workload", "web", dict(W, env={"MODE": "one"}, secrets=[{"secret": "app", "path": "/run/secrets/app"}], mounts=MOUNT)),
        put("workload", "api", dict(W, calls=["web"])),
        put("workload", "done", {"image": "docker.io/library/busybox:1.37", "user": "1000", "lifecycle": "job"}),
        put("workload", "filed", dict(W, files=[{"path": "/etc/app/conf", "text": "key = value\n", "mode": "0440"},
                                                {"path": "/etc/app/blob", "base64": "AAECAwQFBgc="}])),
        put("workload", "held", dict(W, hold="recovering")),
        put("route", "web", {"host": "web.cf.example.com", "to": "web", "port": 8080, "who": "public", "gateway": "home"}))
elif cmd == "volume":  # volume: the volume data alone
    out(put("volume", "data", {"class": "pinned", "size": "64Mi"}))
elif cmd == "cut":  # cut NAME VALUE|- mount|none: a workload with cut_off VALUE (left out for -)
    f = dict(W)
    if args[1] != "-":
        f["cut_off"] = args[1]
    if args[2] == "mount":
        f["mounts"] = MOUNT
    out(put("workload", args[0], f))
elif cmd == "assigned":  # assigned FILE: the fake node's running instances, each with its assignment
    d = json.load(open(args[0]))
    for r in sorted(d.get("instances") or [], key=lambda r: r["assignment"]["name"]):
        if r.get("stopped_at") is None:
            print(r["assignment"]["name"], r["assignment"]["instance"], r["assignment"]["generation"], r.get("start"),
                  json.dumps(r["assignment"], sort_keys=True))
elif cmd == "mtime":  # mtime FILE: its modification time in ns, 0 when absent
    print(os.stat(args[0]).st_mtime_ns if os.path.exists(args[0]) else 0)
elif cmd == "ids":  # ids: each field's and sub-field's name=id, one a line, from `get kind K --field fields` on stdin
    for f in json.load(sys.stdin):
        print("%s=%d" % (f["name"], f["id"]))
        for s in ((f["type"].get("elem") or {}).get("fields") or []):
            print("%s.%s=%d" % (f["name"], s["name"], s["id"]))
elif cmd == "frames":  # frames CONTROL FILE: release 11 reopened on a copy of its stopped store
    # (CONTROL's first session) against release 12's first session in FILE, byte for byte.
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
    r11 = [s for s in ctl if s["cv"] == 11]
    r12 = [s for s in sessions if s["cv"] == 12]
    if not r11 or not r12:
        sys.exit("frames: want a session with release 11 reopened and one with release 12, have cluster versions %s and %s" % (
            [s["cv"] for s in ctl], [s["cv"] for s in sessions]))
    a, b = r11[0]["frames"], r12[0]["frames"]
    # Release 11 before its stop, for the record only: a restart alone can change its set.
    pre = [mask(k, s) for k, s in ([x for x in sessions if x["cv"] == 11] or [{"frames": []}])[-1]["frames"] if k == "assign"]
    ma = [(k, mask(k, s)) for k, s in a]
    mb = [(k, mask(k, s)) for k, s in b]
    seen = set(s for _, s in ma)
    bad = [s for _, s in mb if s not in seen]
    for k in ("peers", "callers", "ready", "mesh_key", "mesh_endpoint"):
        for _, s in b:
            if '"%s":' % k in s:
                bad.append("a frame of release 12 holds %s: %s" % (k, s[:200]))
    wa = [s for k, s in ma if k == "welcome"]
    wb = [s for k, s in mb if k == "welcome"]
    sa = [s for k, s in ma if k == "assign"]
    sb = [s for k, s in mb if k == "assign"]
    if wa != wb[:1] or len(wb) != 1:
        bad.append("the welcomes differ: %s / %s" % (wa, wb))
    if not sa or not sb or sa[-1] != sb[-1] or sb[0] != sa[-1]:
        bad.append("release 12's sets are not release 11's last set, byte for byte")
    for name, fs in (("release 11", a), ("release 12", b)):
        for k in ("assign", "ack", "ping"):
            if not any(x == k for x, _ in fs):
                bad.append("%s's session has no %s frame to compare" % (name, k))
    if '"protocol":15,' not in a[0][1] or '"protocol":15,' not in b[0][1]:
        bad.append("a session is not at protocol 15: %s / %s" % (a[0][1][:200], b[0][1][:200]))
    count = lambda fs: ", ".join("%d %s" % (sum(1 for k, _ in fs if k == x), x) for x in sorted(set(k for k, _ in fs)))
    print("release 11 reopened on a copy: %d frames (%s); release 12 after the raise: %d frames (%s); the last set %d bytes; %d frames before the first welcome; release 11's last set before its stop is %s" % (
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
# Release 11's seed and protocol versions 10 to 15, as this tree's base read them. Release 11
# is open while this slice is held: if release 11's seed or protocol 15 changes before it
# closes, take its pins from main and write them here, then pin release 12 again
# (plans/release-12.md, "Build log: S0").
OLD_PINS="seed 11 sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226
protocol 10 sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28
protocol 11 sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679
protocol 12 sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b
protocol 13 sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6
protocol 14 sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a
protocol 15 sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d"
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
[ "$PMAX" = 16 ] || fail "this tree is release $RA at protocol $PMAX, want release 12 at protocol 16"
say "release $RA seed:      ${SEED#ok }"
say "protocol $PMAX schema: ${PROTO#ok }"
say "release 11 seed and protocol 10 to 15, each as it was:"
say "$OLD_PINS" | sed 's/^/    /'
say "PASS pins: release 12's seed and protocol 16's schema are their pins; release 11's seed and protocol versions 10 to 15 are what they were"

# ======================================================================================
step "2 A fresh store"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
start "$D"
[ "$(fig cluster_version)" = "$RA" ] || fail "a fresh store has cluster version $(fig cluster_version), want $RA"
[ "$(fig failed_entries)" = 0 ] || fail "failed entries on a fresh store: $(fig failed_entries)"
for k in workload node_session; do
	nx 0 get kind "$k" --tenant root --field fields
	say "$OUT" | py ids >"$WORK/ids.fresh.$k" || fail "kind $k's fields on the fresh store: $OUT"
done
say "PASS a release 12 server starts on a fresh store (cluster version $RA, seed ${SEED#ok }, no failed entry)"
stop

# ======================================================================================
step "3 A release 11 store, carried forward"
# release_ref N: the newest commit of release N: the parent of the oldest commit that raised the
# release to N+1, or HEAD when HEAD is release N (this slice, uncommitted on release 11's tree).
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
OLD=$(old_release 11) || fail "release 11 could not be built: $(tail -2 "$WORK/r11.err"); set NEXTGEN_R11 to a release 11 binary"
say "release 11: ${NEXTGEN_R11:-built from commit $(cat "$WORK/r11.ref")}"
O=$WORK/r11
DMAIN=$D D=$O CLI=$OLD
start "$O" "$OLD"
[ "$(fig cluster_version)" = 11 ] || fail "release 11's store has cluster version $(fig cluster_version)"
py tenant a >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant root
nx 0 secret set app --tenant a <<<"not-a-real-secret"
nx 0 secret set tsig --tenant root <<<"bm90LWEtcmVhbC10c2lnLWtleQ=="
py edge "$NODE" >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant root
py apps >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant a
for k in workload node_session; do
	nx 0 get kind "$k" --tenant root --field fields
	say "$OUT" | py ids >"$WORK/ids.r11.$k" || fail "kind $k's fields on release 11's store: $OUT"
	nx 0 get kind "$k" --tenant root --field next_field
	say "$OUT" >"$WORK/next.r11.$k"
done
# The fake node is this tree's binary held to version 15, so it decodes every field protocol 16
# adds; it writes every frame it is sent, as it came, to frames.log (step 5).
mkdir -p "$A"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$O/nextgen.addr")" --node "$NODE" --dir "$A" \
	--script "web=listen:8080,api=listen:8080,filed=listen:8080,held=listen:8080,done=exit:0" --protocol 10-15 \
	--test-frames "$WORK/frames.log" >>"$WORK/fake.log" 2>&1 &
NPID=$!
inlog 30 "$WORK/fake.log" "welcomed "
end=$((SECONDS + 30))
until [ "$(py assigned "$A/instances.json" 2>/dev/null | grep -cE '^(api|filed|web)/0 ')" = 3 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node at 15 does not run api, filed and web after 30 s: $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
sleep 4 # the instances report ready, the job is done, and the store is quiet
pinged "release 11"
nx 0 list instance --tenant a
I0=$OUT
py assigned "$A/instances.json" >"$WORK/assigned.r11"
WELCOMED=$(grep -c 'welcomed ' "$WORK/fake.log")
OADDR=$(cat "$O/nextgen.addr") # the raise listens here again, so the fake node finds it
stop
# Step 5's control: the stopped store, its secret key and the node's directory, copied as they are
# now, for release 11 to reopen after the raise.
cp -Rp "$O" "$WORK/r11ctl" && cp -p "$O.secrets.key" "$WORK/r11ctl.secrets.key" && cp -Rp "$A" "$WORK/agent.ctl" ||
	fail "the copies of the stopped store and the node's directory for step 5"
E0=$(entries_of "$O")
say "under release 11: $(say "$E0" | grep -c .) store entries; the fake node at 15 runs $(cut -d' ' -f1 "$WORK/assigned.r11" | tr '\n' ' ')"

# release-plan on a copy of the stopped store: the plan, and nothing written.
H0=$(tree_sum "$O")
cp -Rp "$O" "$O.copy"
C0=$(entries_of "$O.copy")
"$BIN" debug release-plan --dir "$O.copy" >"$WORK/plan.out" 2>&1
PCODE=$?
[ "$PCODE" = 0 ] || fail "debug release-plan on a copy of the release 11 store exited $PCODE: $(cat "$WORK/plan.out")"
[ "$(entries_of "$O.copy")" = "$C0" ] || fail "debug release-plan changed the copy's store entries"
[ "$("$BIN" log read --dir "$O.copy" --from 1 | grep -c '"type":"finalize"')" = 0 ] || fail "debug release-plan wrote a finalize entry to the copy"
[ "$(tree_sum "$O")" = "$H0" ] || fail "debug release-plan on a copy touched the store's own directory"
rm -rf "$O.copy"

# The raise. The fake node, still running, reconnects to release 12.
CLI=$BIN
n0=$(wc -l <"$O.out")
M0=$(py mtime "$A/instances.json")
start "$O" "$BIN" "$OADDR"
inlog 10 "$O.out" "release $RA brings this store forward from cluster version 11, in one finalize entry"
inlog 10 "$O.out" "finalize written at index "
tail -n +$((n0 + 1)) "$O.out" | sed -En '/brings this store forward/,/finalize written/p' >"$WORK/raise.txt"
grep -E '^  |^release ' "$WORK/raise.txt" >"$WORK/said.server"
sed '$d' "$WORK/plan.out" | sed 's/ would bring this store forward / brings this store forward /; s/; nothing is written here\. The plan:$/. The plan:/' >"$WORK/said.plan"
cmp -s "$WORK/said.plan" "$WORK/said.server" || fail "release-plan's plan is not the one the server printed: $(diff "$WORK/said.plan" "$WORK/said.server" | head -8)"
say "the release $RA server, on release 11's store, printed:"
sed 's/^/    /' "$WORK/said.server"
for want in "+ cut_off (field " "+ mesh_key (field " "+ mesh_endpoint (field " "~ diagnosis R0117: reworded" "+ diagnosis R0118" \
	"~ controller instances:" "~ controller diagnoses:" "diagnoses: + R0118" "cluster version 11 -> $RA"; do
	grep -qF -- "$want" "$WORK/said.server" || fail "the server's plan of the raise lacks \"$want\""
done
[ "$(grep -c 'reads: + workload \[cut_off\] by self' "$WORK/said.server")" = 2 ] || fail "the plan does not add workload cut_off to both declarations' reads"
[ "$("$BIN" log read --dir "$O" --from 1 | grep -c '"type":"finalize"')" = 1 ] || fail "not one finalize entry after the raise"
E1=$(entries_of "$O")
[ "$(say "$E1" | head -n "$(say "$E0" | grep -c .)")" = "$E0" ] || fail "the store entries before the finalize entry changed"
[ "$(fig cluster_version)" = "$RA" ] || fail "cluster version after the raise: $(fig cluster_version)"
[ "$(fig failed_entries)" = 0 ] || fail "failed entries after the raise: $(fig failed_entries)"
# Every workload reads cut_off stay, and every node_session mesh_key and mesh_endpoint empty.
WLS=""
for w in web api done filed held; do
	nx 0 get workload "$w" --tenant a --field cut_off
	[ "$OUT" = stay ] || fail "workload $w reads cut_off \"$OUT\" after the raise, want stay"
	WLS="$WLS $w"
done
nx 0 list node_session --tenant root
NSS=$(say "$OUT" | awk 'NF { print $1 }')
[ -n "$NSS" ] || fail "no node_session in the carried store: $OUT"
for s in $NSS; do
	for f in mesh_key mesh_endpoint; do
		nx 0 get node_session "$s" --tenant root --field "$f"
		[ -z "$OUT" ] || fail "node_session $s reads $f \"$OUT\" after the raise, want empty"
	done
done
# The fake node reconnects and is sent its set by release 12.
end=$((SECONDS + 60))
until [ "$(grep -c 'welcomed ' "$WORK/fake.log")" -gt "$WELCOMED" ] && [ "$(py mtime "$A/instances.json")" -gt "$M0" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node did not reconnect to release $RA and take its set within 60 s: $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
sleep 3
pinged "release 12"
nx 0 list instance --tenant a
[ "$OUT" = "$I0" ] || fail "the instances in a changed through the raise: $OUT, were $I0"
py assigned "$A/instances.json" >"$WORK/assigned.r12"
cmp -s "$WORK/assigned.r11" "$WORK/assigned.r12" || fail "the fake node's instances or assignments changed through the raise: $(diff "$WORK/assigned.r11" "$WORK/assigned.r12" | head -6 | cut -c1-300)"
for s in $NSS; do
	for f in mesh_key mesh_endpoint; do
		nx 0 get node_session "$s" --tenant root --field "$f"
		[ -z "$OUT" ] || fail "node_session $s reads $f \"$OUT\" after the fake node at 15 reconnected, want empty"
	done
done
UNDECLARED_CARRIED=$(fig undeclared_reads)
CF=""
if [ "${SHAPES_CARRY:-1}" = 1 ]; then
	# carry-forward.sh, with the same two binaries: every object, decision and history read the
	# same; the controllers' declarations a fresh store's; no instance started again; the old
	# release refuses the store.
	(cd "$ROOT" && OLD_BIN=$OLD OLD_RELEASE=11 NEW_BIN=$BIN NEW_RELEASE=$RA bash scripts/carry-forward.sh --expect carried) >"$WORK/carry-forward.log" 2>&1 ||
		fail "scripts/carry-forward.sh --expect carried: $(grep '^FAIL' "$WORK/carry-forward.log" | head -5)"
	CF="; scripts/carry-forward.sh --expect carried with the same binaries: $(grep -c '^PASS F' "$WORK/carry-forward.log") checks passed, among them $(grep -c '^PASS F.5' "$WORK/carry-forward.log") that no instance is started again"
	say "  scripts/carry-forward.sh: $(tail -1 "$WORK/carry-forward.log")"
	grep '^    ADDED' "$WORK/carry-forward.log" | sort -u | sed 's/^    /  carry-forward.sh: /'
fi
say "PASS a release 11 store is carried forward in one finalize entry: every workload reads cut_off stay, every node_session reads mesh_key and mesh_endpoint empty, and no instance is started again (workloads$WLS; node_session $(say "$NSS" | tr '\n' ' ')before and after the fake node at 15 reconnected; the instance list and the fake node's instances, each with its identity, generation, start time and assignment, the same byte for byte; the $(say "$E0" | grep -c .) entries before it unchanged, cluster version $RA, no failed entry$CF)"

# The new fields' identities. On the carried store each takes its kind's next free identity, as
# release 11 left it, and every other field and sub-field keeps its own. A fresh store numbers a
# kind's top-level fields before any sub-field (internal/kinds, compile; plans/stage3.md,
# decision 4), so a new top-level field of a kind with records has another identity there:
# workload's cut_off, and every workload sub-field after it. Reads are by name. node_session has
# no record, so its two new fields have the same identities on both.
for k in workload node_session; do
	nx 0 get kind "$k" --tenant root --field fields
	say "$OUT" | py ids >"$WORK/ids.carried.$k" || fail "kind $k's fields on the carried store: $OUT"
done
idof() { sed -n "s/^$2=//p" "$WORK/ids.$1"; }
for k in workload node_session; do
	new=cut_off
	[ "$k" = node_session ] && new='mesh_key|mesh_endpoint'
	grep -vE "^($new)=" "$WORK/ids.carried.$k" | cmp -s - "$WORK/ids.r11.$k" ||
		fail "kind $k's other fields moved through the raise: $(grep -vE "^($new)=" "$WORK/ids.carried.$k" | diff "$WORK/ids.r11.$k" - | head -6)"
done
[ "$(idof carried.workload cut_off)" = "$(cat "$WORK/next.r11.workload")" ] || fail "workload's cut_off is $(idof carried.workload cut_off) on the carried store, and release 11's next free identity was $(cat "$WORK/next.r11.workload")"
[ "$(idof carried.node_session mesh_key)" = "$(cat "$WORK/next.r11.node_session")" ] && [ "$(idof carried.node_session mesh_endpoint)" = "$(($(cat "$WORK/next.r11.node_session") + 1))" ] ||
	fail "node_session's mesh_key and mesh_endpoint are $(idof carried.node_session mesh_key) and $(idof carried.node_session mesh_endpoint), and release 11's next free identity was $(cat "$WORK/next.r11.node_session")"
cmp -s "$WORK/ids.fresh.node_session" "$WORK/ids.carried.node_session" || fail "node_session's identities differ: fresh $(paste -sd' ' "$WORK/ids.fresh.node_session"), carried $(paste -sd' ' "$WORK/ids.carried.node_session")"
grep -v '\.' "$WORK/ids.r11.workload" >"$WORK/top.r11"
grep -v '\.' "$WORK/ids.fresh.workload" | grep -v '^cut_off=' | cmp -s - "$WORK/top.r11" || fail "a fresh store moves workload's top-level fields: $(paste -sd' ' "$WORK/ids.fresh.workload")"
say "  workload, carried: cut_off=$(idof carried.workload cut_off), release 11's next free identity; fresh: cut_off=$(idof fresh.workload cut_off), ports.port=$(idof fresh.workload ports.port) (carried $(idof carried.workload ports.port)), files.size=$(idof fresh.workload files.size) (carried $(idof carried.workload files.size))"
say "  node_session, carried and fresh: $(paste -sd' ' "$WORK/ids.carried.node_session")"
say "PASS the three new fields' identities: each is its kind's next free identity on the carried store, every other field and sub-field keeping the one release 11 gave it (workload cut_off=$(idof carried.workload cut_off); node_session mesh_key=$(idof carried.node_session mesh_key) mesh_endpoint=$(idof carried.node_session mesh_endpoint)); a fresh store gives node_session's two the same, and workload's cut_off $(idof fresh.workload cut_off), since it numbers top-level fields before sub-fields: the plan's \"the same identities on the carried store and on a fresh one\" holds for node_session's two, not for cut_off (plans/release-12.md, \"Build log: S0\")"
say "PASS nextgen debug release-plan on a copy of the release 11 store prints the plan the server then prints, and writes no entry ($(grep -c . "$WORK/said.server") lines, line for line; the copy's $(say "$C0" | grep -c .) entries unchanged, no finalize entry; the store's own directory untouched)"
kill -TERM "$NPID" 2>/dev/null
wait "$NPID" 2>/dev/null
NPID=""
stop
D=$DMAIN

# ======================================================================================
step "4 cut_off replace-now is refused at plan"
start "$D"
py tenant a >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant root
py volume >"$WORK/c.json"
nx 0 apply -f "$WORK/c.json" --tenant a
nx 0 status --field last
B4=$OUT
py cut w1 replace-now none >"$WORK/c.json" && refused "$WORK/c.json" a P0525 "w1.cut_off:" "replace-now on a workload with no mount"
py cut w2 replace-now mount >"$WORK/c.json" && refused "$WORK/c.json" a P0108 "w2.cut_off:" "replace-now on a workload with a mount"
case $PLANNED in
*"error[P0108] w2.cut_off: workload w2 mounts volume data, which is fixed on its node, so it cannot be placed elsewhere while that node is silent: remove cut_off, or keep it at stay"*) ;;
*) fail "the refusal of replace-now on a workload with a mount is not in the plan's words: $PLANNED" ;;
esac
nx 0 status --field last
[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT"
# What is accepted: cut_off stay, or left out, with a mount or without.
for c in "w3 stay none" "w4 stay mount" "w5 - none" "w6 - mount"; do
	# shellcheck disable=SC2086
	py cut $c >"$WORK/c.json"
	nx 0 plan -f "$WORK/c.json" --tenant a
done
say "PASS cut_off replace-now is refused at plan as not built (P0525), and on a workload with a mount as [replace-pinned]; nothing is written ([replace-pinned] is P0108; by plan and by apply, the index staying $B4; cut_off stay, and cut_off left out, plan with a mount and without)"
UNDECLARED_FRESH=$(fig undeclared_reads)
stop

# ======================================================================================
step "5 What a fake node held to version 15 is sent, before and after the raise"
# The control: release 11 reopens the copy of its stopped store, made in step 3, and a fake node at
# 15 on the copy of the node's directory, as it was at the stop, takes its sets. A restart alone
# can change a set (a grant enrolled at the next start adds a member to a route), so what release
# 12 sent after the raise is held against this, not against release 11 before its stop.
D=$WORK/r11ctl CLI=$OLD
start "$WORK/r11ctl" "$OLD"
[ "$(fig cluster_version)" = 11 ] || fail "release 11 reopened its copy at cluster version $(fig cluster_version)"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$WORK/r11ctl/nextgen.addr")" --node "$NODE" --dir "$WORK/agent.ctl" \
	--script "web=listen:8080,api=listen:8080,filed=listen:8080,held=listen:8080,done=exit:0" --protocol 10-15 \
	--test-frames "$WORK/frames.ctl" >>"$WORK/fake.ctl.log" 2>&1 &
NPID=$!
inlog 30 "$WORK/fake.ctl.log" "welcomed "
end=$((SECONDS + 30))
until grep -q '^{"assign"' "$WORK/frames.ctl" 2>/dev/null; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node at 15 had no set from release 11 reopened in 30 s: $(tail -3 "$WORK/fake.ctl.log")"
	sleep 0.2
done
sleep 4 # as long as release 11's own session ran before its stop, once its instances ran
pinged "release 11 reopened" "$WORK/frames.ctl"
kill -TERM "$NPID" 2>/dev/null
wait "$NPID" 2>/dev/null
NPID=""
stop
D=$DMAIN CLI=$BIN
python3 -I "$WORK/shapes.py" frames "$WORK/frames.ctl" "$WORK/frames.log" >"$WORK/frames.out" 2>&1 || fail "the frames differ: $(head -6 "$WORK/frames.out")"
say "  $(head -1 "$WORK/frames.out")"
say "PASS a fake node held to version 15 is sent, byte for byte, the frames a release 11 control plane sends it (release 11 reopened on a copy of the same stopped store, with a fake node at 15 on a copy of the node's directory at the stop, against release 12 after the raise: every frame release 12 sent it is the same bytes as one release 11 sent, its session number, a set's version, an ack's sequence number, a ping's tick and the welcome's cluster version, 11 then 12, aside; release 12's sets are release 11's last set; no peers, callers, ready, mesh_key or mesh_endpoint)"

# ======================================================================================
step "6 Undeclared reads"
[ "$UNDECLARED_CARRIED" = 0 ] || fail "undeclared reads on the carried store: $UNDECLARED_CARRIED"
[ "$UNDECLARED_FRESH" = 0 ] || fail "undeclared reads on the fresh store: $UNDECLARED_FRESH"
say "PASS status reads undeclared_reads 0 (the carried store, once the fake node at 15 had taken its set from release 12; the fresh store, after step 4)"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"

PASSED=1
say ""
say "PASS all steps"
