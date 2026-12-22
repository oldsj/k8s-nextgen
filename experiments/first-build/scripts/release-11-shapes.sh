#!/usr/bin/env bash
# release-11-shapes.sh: release 11's shapes (plans/release-11.md, slice S0). Release 11 lands its
# whole seed and node protocol 15's schema first: the kind file_content, the file record's content
# and size, a tenant's files quota, R0117, the changed controller declarations, and in protocol
# 15 a file by digest, the fetch of what a node lacks and a restore order's key identifier. Plan
# refuses each shape that is declared and not built, by name; nothing fills the rest yet.
#
#   scripts/release-11-shapes.sh
#   NEXTGEN=/path/to/nextgen scripts/release-11-shapes.sh   # a prebuilt binary
#   NEXTGEN_R10=/path/to/release-10 scripts/release-11-shapes.sh
#   SHAPES_CARRY=0 scripts/release-11-shapes.sh              # without carry-forward.sh in step 3
#
# Everything runs on this machine: servers on loopback and a fake node. No machine is used.
#
# Step 1: the pins. Step 2: a fresh store. Step 3: a release 10 store, made by release 10 built
# from this repository's history (its newest commit, found from internal/release; R10_REF a
# commit; NEXTGEN_R10 a binary), with a workload that declares files and a fake node of this
# binary held to protocol 14: release-plan on a copy, then the raise; the workload's files and
# the fake node's instance and assignment through it; scripts/carry-forward.sh with the same two
# binaries; then the new sub-fields' identities against the fresh store's. The workload declares
# four files, one of them empty and one of 6144 bytes, and what the node at 14 was sent of them
# is read from the fake node's log, by size and SHA-256, before and after the raise: its state
# file drops every file's content, so it cannot show it. Step 4: each shape that is declared
# and not built, refused at plan with the index unmoved.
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
#   - plan's refusals "error[CODE] NAME.FIELD: ..." or "error[CODE] NAME: ...", exit 2;
#   - `get KIND NAME --field F`, `status --field` cluster_version, last, failed_entries,
#     undeclared_reads; `log read --dir D`;
#   - the fake node's `--protocol LO-HI`, its log line "welcomed SESSION" and its state file
#     DIR/instances.json, which holds each instance's assignment as the node was last sent it
#     (secret values and file content dropped);
#   - the fake node's lines "file INSTANCE generation G: PATH N bytes sha256 HEX mode M user U",
#     printed once in each session for the files it is sent, and again when they change.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOP=$(cd "$ROOT/../.." && pwd)
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$ROOT/internal/release/release.go") # this tree's release
# This script tests release 11's own raise and shapes, so on a later release it says so and
# stops; scripts/release-12-shapes.sh tests release 12's. Run it at release 11's last commit to
# see it again.
if [ "$RA" != 11 ]; then
	printf 'SKIP release-11-shapes.sh: this tree is release %s, and the script tests release 11 itself; run it at release 11'"'"'s last commit\n' "$RA"
	exit 0
fi
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-11-shapes.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
TOK=$WORK/tokens
D=$WORK/main A=$WORK/agent
NODE=fake-a
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 TOKEN_owner=""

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
py() { python3 -I "$WORK/shapes.py" "$@"; }
# filelines N: the fake node's "file" lines for filed/0 in its Nth session, from its log: each
# declared file as the node was sent it, by size and SHA-256.
filelines() { awk -v n="$1" '/welcomed /{ s++ } s == n && /^file filed\/0 /' "$WORK/fake.log"; }
entries_of() { "$BIN" log read --dir "$1" --from 1 | grep '"entry":' | sed 's/"term":[0-9]*,//'; }
tree_sum() { (cd "$1" && find . -type f | LC_ALL=C sort | xargs shasum -a 256) | shasum -a 256; }
# still_index: the store's last index in OUT, once two reads 3 s apart are equal (at most 45 s,
# then the last read): a controller's decision on an earlier step may land late.
still_index() {
	local a="" n
	for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
		nx 0 status --field last
		[ "$OUT" = "$a" ] && return 0
		a=$OUT
		sleep 3
	done
	nx 0 status --field last
}
# refused FILE TENANT CODE AT WHAT: plan and apply of FILE are refused with CODE at AT (NAME
# or NAME.FIELD), and the store's index does not move.
refused() {
	local b4
	still_index
	b4=$OUT
	nx 2 plan -f "$1" --tenant "$2"
	need "error[$3] $4" "plan of $5"
	say "  $5: $(say "$OUT" | grep -F "error[$3] $4" | head -1 | cut -c1-200)"
	nx any apply -f "$1" --tenant "$2"
	[ "$CODE" != 0 ] || fail "apply of $5 exited 0: $OUT"
	need "error[$3] $4" "apply of $5"
	nx 0 status --field last
	[ "$OUT" = "$b4" ] || fail "$5: the store's index moved from $b4 to $OUT"
}

cat >"$WORK/shapes.py" <<'PY'
import base64, json, os, sys

cmd, args = sys.argv[1], sys.argv[2:]

def out(*changes):
    print(json.dumps({"changes": list(changes)}))

def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}

W = {"image": "docker.io/library/busybox:1.37", "user": "1000", "ports": [{"port": 8080}]}
FILES = [{"path": "/etc/app/conf", "text": "key = value\n", "mode": "0440"},
         {"path": "/etc/app/blob", "base64": "AAECAwQFBgc="},
         {"path": "/etc/app/empty", "text": ""},
         {"path": "/etc/app/large", "base64": base64.b64encode(bytes(range(256)) * 24).decode()}]

if cmd == "tenant":  # tenant NAME [FIELDS-JSON]
    f = {"description": "made by scripts/release-11-shapes.sh"}
    f.update(json.loads(args[1]) if len(args) > 1 else {})
    out(put("tenant", args[0], f))
elif cmd == "filed":  # filed NAME [EXTRA-JSON for the first file]: a workload declaring four files
    fs = [dict(x) for x in FILES]
    fs[0].update(json.loads(args[1]) if len(args) > 1 else {})
    out(put("workload", args[0], dict(W, files=fs)))
elif cmd == "content":  # content NAME: a person's put of a file_content
    out(put("file_content", args[0], {"sha256": "0" * 64, "size": 12, "text": "key = value\n"}))
elif cmd == "assigned":  # assigned FILE: the fake node's running instances, each with its assignment
    d = json.load(open(args[0]))
    for r in sorted(d.get("instances") or [], key=lambda r: r["assignment"]["name"]):
        if r.get("stopped_at") is None:
            print(r["assignment"]["name"], r.get("start"), json.dumps(r["assignment"], sort_keys=True))
elif cmd == "mtime":  # mtime FILE: its modification time in ns, 0 when absent
    print(os.stat(args[0]).st_mtime_ns if os.path.exists(args[0]) else 0)
elif cmd == "subs":  # subs: the files field's sub-fields, from `get kind K --field fields` on stdin
    for f in json.load(sys.stdin):
        if f["name"] == "files":
            print(" ".join("%s=%d" % (s["name"], s["id"]) for s in f["type"]["elem"]["fields"]))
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
# Release 10 is closed: its seed and protocol versions 10 to 14 are final, and none may move.
OLD_PINS="seed 10 sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20
protocol 10 sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28
protocol 11 sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679
protocol 12 sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b
protocol 13 sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6
protocol 14 sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a"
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
[ "$RA" = 11 ] && [ "$PMAX" = 15 ] || fail "this tree is release $RA at protocol $PMAX, want release 11 at protocol 15"
say "release $RA seed:      ${SEED#ok }"
say "protocol $PMAX schema: ${PROTO#ok }"
say "PASS pins: release 11's seed and protocol 15's schema are their pins; release 10's seed and protocol versions 10 to 14 are what they were"

# ======================================================================================
step "2 A fresh store"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
start "$D"
[ "$(fig cluster_version)" = "$RA" ] || fail "a fresh store has cluster version $(fig cluster_version), want $RA"
[ "$(fig failed_entries)" = 0 ] || fail "failed entries on a fresh store: $(fig failed_entries)"
for k in workload placement; do
	nx 0 get kind "$k" --tenant root --field fields
	say "$OUT" | py subs >"$WORK/subs.fresh.$k" || fail "kind $k's fields on the fresh store: $OUT"
done
say "PASS a release 11 server starts on a fresh store (cluster version $RA, seed ${SEED#ok }, no failed entry)"
stop

# ======================================================================================
step "3 A release 10 store with declared files, carried forward"
# release_ref N: the newest commit of release N: the parent of the oldest commit that raised the
# release to N+1, or HEAD when HEAD is release N.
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
OLD=$(old_release 10) || fail "release 10 could not be built: $(tail -2 "$WORK/r10.err"); set NEXTGEN_R10 to a release 10 binary"
say "release 10: ${NEXTGEN_R10:-built from commit $(cat "$WORK/r10.ref")}"
O=$WORK/r10
DMAIN=$D D=$O CLI=$OLD
start "$O" "$OLD"
[ "$(fig cluster_version)" = 10 ] || fail "release 10's store has cluster version $(fig cluster_version)"
py tenant a >"$WORK/tenant-a.json"
nx 0 apply -f "$WORK/tenant-a.json" --tenant root
py filed filed >"$WORK/filed.json"
nx 0 apply -f "$WORK/filed.json" --tenant a
# The fake node is this tree's binary held to version 14, so it decodes every field protocol 15
# adds: a name release 11 sent it that release 10 did not would be in its state file.
mkdir -p "$A"
NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$O/nextgen.addr")" --node "$NODE" --dir "$A" \
	--script "filed=listen:8080" --protocol 10-14 >>"$WORK/fake.log" 2>&1 &
NPID=$!
inlog 30 "$WORK/fake.log" "welcomed "
end=$((SECONDS + 30))
until [ -n "$(py assigned "$A/instances.json" 2>/dev/null | grep '^filed/0 ')" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node at 14 holds no instance of filed after 30 s: $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
nx 0 list instance --tenant a
I0=$OUT
sleep 2 # the instance reports ready, and the store is quiet
nx 0 get workload filed --tenant a --field files
F0=$OUT
py assigned "$A/instances.json" >"$WORK/assigned.r10"
grep -q '"files": \[{' "$WORK/assigned.r10" || fail "the fake node's assignment of filed under release 10 holds no file: $(cat "$WORK/assigned.r10")"
WELCOMED=$(grep -c 'welcomed ' "$WORK/fake.log")
filelines "$WELCOMED" >"$WORK/files.r10"
[ "$(grep -c . "$WORK/files.r10")" = 4 ] || fail "the fake node at 14 logged not 4 files of filed under release 10: $(cat "$WORK/files.r10")"
{ grep -q ': /etc/app/empty 0 bytes sha256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ' "$WORK/files.r10" &&
	grep -q ': /etc/app/large 6144 bytes sha256 ' "$WORK/files.r10"; } || fail "the fake node at 14 was not sent the empty file and the 6144-byte one under release 10: $(cat "$WORK/files.r10")"
say "under release 10: workload filed declares four files; the fake node at 14 runs $(cut -d' ' -f1 "$WORK/assigned.r10" | tr '\n' ' ')and was sent:"
sed 's/^/    /' "$WORK/files.r10"
OADDR=$(cat "$O/nextgen.addr") # the raise listens here again, so the fake node finds it
stop
E0=$(entries_of "$O")

# release-plan on a copy of the stopped store: the plan, and nothing written.
H0=$(tree_sum "$O")
cp -Rp "$O" "$O.copy"
C0=$(entries_of "$O.copy")
"$BIN" debug release-plan --dir "$O.copy" >"$WORK/plan.out" 2>&1
PCODE=$?
[ "$PCODE" = 0 ] || fail "debug release-plan on a copy of the release 10 store exited $PCODE: $(cat "$WORK/plan.out")"
[ "$(entries_of "$O.copy")" = "$C0" ] || fail "debug release-plan changed the copy's store entries"
[ "$("$BIN" log read --dir "$O.copy" --from 1 | grep -c '"type":"finalize"')" = 0 ] || fail "debug release-plan wrote a finalize entry to the copy"
[ "$(tree_sum "$O")" = "$H0" ] || fail "debug release-plan on a copy touched the store's own directory"
rm -rf "$O.copy"

# The raise. The fake node, still running, reconnects to release 11.
CLI=$BIN
n0=$(wc -l <"$O.out")
M0=$(py mtime "$A/instances.json")
start "$O" "$BIN" "$OADDR"
inlog 10 "$O.out" "release $RA brings this store forward from cluster version 10, in one finalize entry"
inlog 10 "$O.out" "finalize written at index "
tail -n +$((n0 + 1)) "$O.out" | sed -En '/brings this store forward/,/finalize written/p' >"$WORK/raise.txt"
grep -E '^  |^release ' "$WORK/raise.txt" >"$WORK/said.server"
sed '$d' "$WORK/plan.out" | sed 's/ would bring this store forward / brings this store forward /; s/; nothing is written here\. The plan:$/. The plan:/' >"$WORK/said.plan"
cmp -s "$WORK/said.plan" "$WORK/said.server" || fail "release-plan's plan is not the one the server printed: $(diff "$WORK/said.plan" "$WORK/said.server" | head -8)"
say "the release $RA server, on release 10's store, printed:"
sed 's/^/    /' "$WORK/said.server"
say "PASS nextgen debug release-plan on a copy of the release 10 store prints the plan the server then prints, and writes no entry ($(grep -c . "$WORK/said.server") lines, line for line; the copy's $(say "$C0" | grep -c .) entries unchanged, no finalize entry; the store's own directory untouched)"

for want in "+ kind file_content" "+ files (field " "+ sub-field content (field " "+ sub-field size (field " "~ diagnosis R0115: reworded" "+ diagnosis R0117" \
	"~ diagnosis R0210: reworded" "~ controller instances:" "~ controller diagnoses:" "~ controller sign-in:" "~ controller backups:" "cluster version 10 -> $RA"; do
	grep -qF -- "$want" "$WORK/said.server" || fail "the server's plan of the raise lacks \"$want\""
done
[ "$(grep -c '+ sub-field content (field ' "$WORK/said.server")" = 2 ] || fail "the plan does not add content to both kinds' files"
[ "$("$BIN" log read --dir "$O" --from 1 | grep -c '"type":"finalize"')" = 1 ] || fail "not one finalize entry after the raise"
E1=$(entries_of "$O")
[ "$(say "$E1" | head -n "$(say "$E0" | grep -c .)")" = "$E0" ] || fail "the store entries before the finalize entry changed"
[ "$(fig cluster_version)" = "$RA" ] || fail "cluster version after the raise: $(fig cluster_version)"
[ "$(fig failed_entries)" = 0 ] || fail "failed entries after the raise: $(fig failed_entries)"
nx 0 get workload filed --tenant a --field files
[ "$OUT" = "$F0" ] || fail "workload filed's files after the raise: $OUT, were $F0"
# The fake node reconnects and is sent its set by release 11.
end=$((SECONDS + 60))
until [ "$(grep -c 'welcomed ' "$WORK/fake.log")" -gt "$WELCOMED" ] && [ "$(py mtime "$A/instances.json")" -gt "$M0" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node did not reconnect to release $RA and take its set within 60 s: $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
sleep 2
nx 0 list instance --tenant a
[ "$OUT" = "$I0" ] || fail "the instances in a changed through the raise: $OUT, were $I0"
py assigned "$A/instances.json" >"$WORK/assigned.r11"
cmp -s "$WORK/assigned.r10" "$WORK/assigned.r11" || fail "the fake node's instances or assignments changed through the raise: $(diff "$WORK/assigned.r10" "$WORK/assigned.r11" | head -6 | cut -c1-300)"
grep -q '"digest"' "$WORK/assigned.r11" && fail "the fake node at 14 was sent a file by digest"
# What the node was sent, by size and SHA-256: its state file above drops every file's content.
end=$((SECONDS + 10))
until n=$(grep -c 'welcomed ' "$WORK/fake.log"); filelines "$n" >"$WORK/files.r11"; [ "$(grep -c . "$WORK/files.r11")" -ge 4 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node at 14 logged no files of filed in its session with release $RA after 10 s: $(tail -3 "$WORK/fake.log")"
	sleep 0.2
done
cmp -s "$WORK/files.r10" "$WORK/files.r11" || fail "the files the fake node at 14 was sent changed through the raise: $(diff "$WORK/files.r10" "$WORK/files.r11" | grep '^[<>]' | head -8 | cut -c1-200)"
[ "$(fig undeclared_reads)" = 0 ] || fail "undeclared reads after the raise: $(fig undeclared_reads)"
CF=""
if [ "${SHAPES_CARRY:-1}" = 1 ]; then
	# carry-forward.sh, with the same two binaries: every object, decision and history read the
	# same; the controllers' declarations a fresh store's; the old release refuses the store.
	(cd "$ROOT" && OLD_BIN=$OLD OLD_RELEASE=10 NEW_BIN=$BIN NEW_RELEASE=$RA bash scripts/carry-forward.sh --expect carried) >"$WORK/carry-forward.log" 2>&1 ||
		fail "scripts/carry-forward.sh --expect carried: $(grep '^FAIL' "$WORK/carry-forward.log" | head -5)"
	CF="; scripts/carry-forward.sh --expect carried with the same binaries: $(grep -c '^PASS F' "$WORK/carry-forward.log") checks passed, $(tail -1 "$WORK/carry-forward.log" | sed 's/^PASS carry-forward: //; s/, in [0-9]* s$//')"
	say "  scripts/carry-forward.sh: $(tail -1 "$WORK/carry-forward.log")"
fi
say "PASS a release 10 store is carried forward in one finalize entry: the plan's lines; a workload with declared files reads the same, byte for byte, and its instance keeps its identity, generation and start time (the entries before it unchanged, cluster version $RA, no failed entry, no undeclared read$CF)"
say "PASS a fake node held to version 14 is sent what release 10 sent it (its instances, each with its assignment as the node decodes it with protocol 15's types, the same byte for byte before and after the raise; each of filed's four files as sent, an empty one and one of 6144 bytes among them, the same size and SHA-256 before and after; no file sent by digest)"

for k in workload placement; do
	nx 0 get kind "$k" --tenant root --field fields
	say "$OUT" | py subs >"$WORK/subs.carried.$k" || fail "kind $k's fields on the carried store: $OUT"
	cmp -s "$WORK/subs.fresh.$k" "$WORK/subs.carried.$k" || fail "kind $k's files sub-fields: fresh $(cat "$WORK/subs.fresh.$k"), carried $(cat "$WORK/subs.carried.$k")"
	say "  $k.files: $(cat "$WORK/subs.carried.$k")"
done
new_subs() { tr ' ' '\n' <"$WORK/subs.carried.$1" | grep -E '^(content|size)=' | paste -sd' ' -; }
say "PASS the file record's new sub-fields have the same identities on the carried store and on a fresh one (workload.files: $(new_subs workload); placement.files: $(new_subs placement); every other sub-field the same too)"
kill -TERM "$NPID" 2>/dev/null
wait "$NPID" 2>/dev/null
NPID=""
stop
D=$DMAIN

# ======================================================================================
step "4 Each shape that is declared and not built is refused at plan, by name"
start "$D"
py tenant a >"$WORK/tenant-a.json"
nx 0 apply -f "$WORK/tenant-a.json" --tenant root
still_index
B4=$OUT
py content c1 >"$WORK/c.json" && refused "$WORK/c.json" a P0409 "c1:" "a person's put of a file_content"
py filed w1 '{"content":"c1"}' >"$WORK/c.json" && refused "$WORK/c.json" a P0409 "w1.files[0].content:" "a declared file that sets content"
py filed w2 '{"size":12}' >"$WORK/c.json" && refused "$WORK/c.json" a P0409 "w2.files[0].size:" "a declared file that sets size"
nx 0 status --field last
[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT"
# What is accepted: a workload's files as before, and the quota at its default; and, since
# slice F1 built it (plans/release-11.md), a tenant's files quota at another value.
py filed w3 >"$WORK/c.json"
nx 0 plan -f "$WORK/c.json" --tenant a
py tenant b '{"files":"64Mi"}' >"$WORK/c.json"
nx 0 plan -f "$WORK/c.json" --tenant root
py tenant b '{"files":"1Gi"}' >"$WORK/c.json"
nx 0 plan -f "$WORK/c.json" --tenant root
say "PASS declared and not built, each refused at plan by name: a put of a file_content, a file that sets content (P0409 for a file_content, a file's content and its size, by plan and by apply, the index staying $B4; a workload's files as before, and a quota of 64Mi and, built in F1, of 1Gi plan)"
[ "$(fig undeclared_reads)" = 0 ] || fail "undeclared reads: $(fig undeclared_reads)"
stop
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"

PASSED=1
say ""
say "PASS all steps"
