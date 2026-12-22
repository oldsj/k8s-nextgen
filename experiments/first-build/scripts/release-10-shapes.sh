#!/usr/bin/env bash
# release-10-shapes.sh: release 10's shapes (plans/release-10-shapes.md), for three plans at
# once: plans/first-fifteen-minutes.md slice 2, plans/two-tenants.md slice T0 and
# plans/lose-the-machine.md slice L0. Release 10 and node protocol version 14 declare kinds,
# fields, values, diagnoses and messages that nothing runs yet. Plan refuses each one that is
# declared and not built, by name and code; the rest is accepted and inert.
#
#   scripts/release-10-shapes.sh
#   NEXTGEN=/path/to/nextgen scripts/release-10-shapes.sh    # a prebuilt binary
#   SHAPES_SCRIPTS=0 scripts/release-10-shapes.sh            # without step 7
#
# Everything runs on this machine: servers on loopback and a fake node. No machine is used.
# The proof is kept light on purpose (release 10 stays open to amendment until the standing
# install takes it); the gate runs the other scripts.
#
# Step 1: the pins. Step 2: a fresh store. Step 3: release 10 carries a release 9 or 8 store
# forward in one finalize entry, the controllers' declarations with the kinds, and the older
# release then refuses it; each store made by its release built from this repository's history (NEXTGEN_R9 names a
# prebuilt one; R9_REF a commit; without either, release 9's newest commit is found from
# internal/release). Step 4: each shape that is declared and not built, refused at plan with
# the index unmoved. Step 5: what is accepted. Step 6: a fake node at protocol version 13.
# Step 7: scripts/stage1.sh and the fake node steps of scripts/groups.sh, against this binary.
#
# It needs bash 3.2, python3 and git, prints each step's result, and on any failure prints the
# step and exits 1. Every server runs with the test hooks, and an undeclared read by a
# controller fails the script.
#
# What it relies on from nextgen:
#   - `debug seed --check` and `debug protocol --check` print "ok HASH";
#   - a server's start on an older store prints "release N brings this store forward from
#     cluster version M, in one finalize entry", then the plan's lines, "+ FIELD (field N):
#     TYPE, default D", or, refused, "release N refuses this store" or "does not bring this
#     store forward";
#   - plan's refusals "error[CODE] NAME.FIELD: ..." or "error[CODE] NAME: ...", exit 2;
#   - `get KIND NAME --field F`, `list grant`, `status --field` cluster_version, last,
#     failed_entries, undeclared_reads; `node NAME`; `log read --dir D`;
#   - the fake node's state file DIR/instances.json and its file DIR/orders, where it notes
#     each backup and restore order it is sent (internal/fakenode/shapes10.go).
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOP=$(cd "$ROOT/../.." && pwd)
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$ROOT/internal/release/release.go") # this tree's release
# Release 10 is closed: the standing install took it. This script tests release 10's own raise
# and shapes, so on a later release it says so and stops; scripts/release-11-shapes.sh tests
# release 11's. Run it at release 10's last commit to see it again.
if [ "$RA" != 10 ]; then
	printf 'SKIP release-10-shapes.sh: this tree is release %s, and the script tests release 10 itself; run it at release 10'"'"'s last commit\n' "$RA"
	exit 0
fi
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-10-shapes.XXXXXX")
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

# start DIR [BINARY]: a server on DIR's store (made at the first start).
start() {
	local dir=$1 bin=${2:-$BIN} i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" >>"$dir.out" 2>>"$dir.err" &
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
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
fig() { nx 0 status --field "$1"; say "$OUT"; }
# inlog SECS FILE TEXT: until FILE holds a line with TEXT.
inlog() {
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2")"
		sleep 0.2
	done
}
# waitfor SECS TEXT ARGS...: until nextgen ARGS prints TEXT.
waitfor() {
	local end=$((SECONDS + $1)) text=$2
	shift 2
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && has "$text" && return 0
		[ "$SECONDS" -ge "$end" ] && fail "nextgen $* does not print \"$text\" after $1 s: $OUT"
		sleep 0.5
	done
}
py() { python3 -I "$WORK/shapes.py" "$@"; }
# refused FILE TENANT CODE AT WHAT: plan and apply of FILE are refused with CODE at AT (NAME
# or NAME.FIELD), and the store's index does not move.
refused() {
	local b4
	nx 0 status --field last
	b4=$OUT
	nx 2 plan -f "$1" --tenant "$2"
	need "error[$3] $4" "plan of $5"
	say "  $5: $(say "$OUT" | grep -F "error[$3] $4" | head -1)"
	nx any apply -f "$1" --tenant "$2"
	[ "$CODE" != 0 ] || fail "apply of $5 exited 0: $OUT"
	need "error[$3] $4" "apply of $5"
	nx 0 status --field last
	[ "$OUT" = "$b4" ] || fail "$5: the store's index moved from $b4 to $OUT"
}

cat >"$WORK/shapes.py" <<'PY'
import json, sys

cmd, args = sys.argv[1], sys.argv[2:]

def out(*changes):
    print(json.dumps({"changes": list(changes)}))

def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}

if cmd == "tenant":  # tenant NAME [FIELDS-JSON]
    f = {"description": "made by scripts/release-10-shapes.sh"}
    f.update(json.loads(args[1]) if len(args) > 1 else {})
    out(put("tenant", args[0], f))
elif cmd == "volume":  # volume NAME [FIELDS-JSON]: class and size, and what is given
    f = {"class": "pinned", "size": "1Gi"}
    f.update(json.loads(args[1]) if len(args) > 1 else {})
    out(put("volume", args[0], f))
elif cmd == "app":  # app: workload app with volume data mounted, and the volume
    out(put("volume", "data", {"class": "pinned", "size": "1Gi"}),
        put("workload", "app", {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 8080}],
                                "mounts": [{"volume": "data", "path": "/data"}]}))
elif cmd == "domain":  # domain NAME CERTIFICATES
    out(put("domain", args[0], {"domain": "shapes.example.com", "certificates": args[1]}))
elif cmd == "route":  # route NAME WHO
    out(put("route", args[0], {"host": args[0] + ".shapes.example.com", "to": "app", "port": 8080, "who": args[1]}))
elif cmd == "signin":  # signin NAME
    out(put("sign_in", args[0], {"person": "00000000-0000-0000-0000-000000000001", "code": "ABCD-EFGH",
                                 "made": "2026-12-12T00:00:00Z", "ends": "2026-12-13T00:00:00Z"}))
elif cmd == "target":  # target NAME ADDRESS
    out(put("backup_target", args[0], {"address": args[1], "credential": "backup-target"}))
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
# What the release 8 and 9 seeds and protocol versions 10 to 13 were pinned to before release
# 10; none may move.
OLD_PINS="seed 8 sha256:76eb7574f16901e4806deece66b2400467ad5de1e86c8944ba152353ac299d22
seed 9 sha256:fa29b3f39356c1b73eb4fd6780dd5de96d104e77de5d4adb58e2c4fc1c0b7ef6
protocol 10 sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28
protocol 11 sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679
protocol 12 sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b
protocol 13 sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6"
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
[ "$RA" = 10 ] && [ "$PMAX" = 14 ] || fail "this tree is release $RA at protocol $PMAX, want release 10 at protocol 14"
say "release $RA seed:      ${SEED#ok }"
say "protocol $PMAX schema: ${PROTO#ok }"
say "PASS pins: release 10's seed and protocol 14's schema are their pins; the release 8 and 9 seeds and protocol versions 10, 11, 12 and 13 are what they were"

# ======================================================================================
step "2.1 A fresh store"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
start "$D"
[ "$(fig cluster_version)" = "$RA" ] || fail "a fresh store has cluster version $(fig cluster_version), want $RA"
[ "$(fig failed_entries)" = 0 ] || fail "failed entries on a fresh store: $(fig failed_entries)"
say "PASS 2.1 a release 10 server starts on a fresh store and its seed is the pin (cluster version $RA, ${SEED#ok })"
stop

# ======================================================================================
step "3 A release 9 or 8 store under release 10: carried"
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
	say "$WORK/nextgen-r$n"
}
entries() { "$BIN" log read --dir "$1" | grep -c '"entry":'; }
# The sign-in controller's declaration changed in release 10 (plans/first-fifteen-minutes.md,
# slice 7: it acts on gateway and sign_in, and has a due on a sign_in's ends), and
# controller:backups is new (plans/lose-the-machine.md, L1). The finalize entry writes both
# declarations with the kinds (plans/carry-forward.md, "Build log: controller declarations").
for n in 9 8; do
	OLD=$(old_release $n) || fail "release $n could not be built: $(tail -2 "$WORK/r$n.err"); set NEXTGEN_R$n to a release $n binary"
	O=$WORK/r$n
	DMAIN=$D
	D=$O
	CLI=$OLD
	start "$O" "$OLD"
	[ "$(fig cluster_version)" = "$n" ] || fail "release $n's store has cluster version $(fig cluster_version)"
	py tenant a >"$WORK/tenant-a.json"
	nx 0 apply -f "$WORK/tenant-a.json" --tenant root
	py volume data >"$WORK/volume-data.json"
	nx 0 apply -f "$WORK/volume-data.json" --tenant a
	nx 0 get volume data --tenant a --field id
	VID=$OUT
	stop
	CLI=$BIN
	n0=$(wc -l <"$O.out")
	start "$O"
	inlog 10 "$O.out" "release $RA brings this store forward from cluster version $n, in one finalize entry"
	inlog 10 "$O.out" "finalize written at index "
	tail -n +$((n0 + 1)) "$O.out" | sed -n '/brings this store/,/finalize written/p' >"$WORK/raise-$n.txt"
	for want in "+ hostnames (field 5)" "+ backup (field 4)" "+ kind backup_target" "+ actor controller:backups" \
		"~ controller sign-in: its declaration changes in acts_on, due, reads" "+ controller backups: declared" "cluster version $n -> $RA"; do
		grep -qF -- "$want" "$WORK/raise-$n.txt" || fail "the server's plan of the raise from $n lacks \"$want\": $(cat "$WORK/raise-$n.txt")"
	done
	say "the release $RA server, on release $n's store, printed:"
	grep -E 'brings this store|controller|cluster version|finalize written' "$WORK/raise-$n.txt" | sed 's/^/    /'
	[ "$("$BIN" log read --dir "$O" | grep -c '"type":"finalize"')" = 1 ] || fail "not one finalize entry after the raise from $n"
	[ "$(fig cluster_version)" = "$RA" ] || fail "cluster version after the raise from $n: $(fig cluster_version)"
	[ "$(fig failed_entries)" = 0 ] || fail "failed entries after the raise from $n: $(fig failed_entries)"
	nx 0 get volume data --tenant a --field id
	[ "$OUT" = "$VID" ] || fail "volume data's identity after the raise: $OUT, was $VID"
	nx 0 get volume data --tenant a --field backup
	[ "$OUT" = on ] || fail "volume data's backup after the raise: $OUT, want on"
	nx 0 get controller sign-in --tenant root --field acts_on
	has '"gateway"' && has '"sign_in"' || fail "controller sign-in's declaration after the raise from $n acts on $OUT"
	nx 0 controllers --order
	[ "$(say "$OUT" | grep -c '^controller:')" = 10 ] && has "controller:backups" || fail "controllers --order after the raise from $n: $OUT"
	[ "$(fig undeclared_reads)" = 0 ] || fail "undeclared reads after the raise from $n: $(fig undeclared_reads)"
	say "    cluster version $RA; volume data keeps its identity and reads backup on; sign-in's declaration acts on gateway and sign_in; 10 controllers run, backups among them"
	stop
	E0=$(entries "$O")
	rm -f "$O/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$OLD" server --dir "$O" --tokens "$TOK" --secret-key "$O.secrets.key" >"$WORK/r$n-again.out" 2>"$WORK/r$n-again.err" &
	PID=$!
	i=0
	while kill -0 "$PID" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "release $n neither served nor exited within 30 s on the raised store"
		[ -f "$O/nextgen.addr" ] && [ $i -gt 20 ] && fail "release $n serves the store release $RA raised"
		sleep 0.1
	done
	wait "$PID"
	CN=$?
	PID=""
	[ "$CN" != 0 ] || fail "release $n exited 0 on the raised store"
	grep -qF "(P0506)" "$WORK/r$n-again.err" || fail "release $n's refusal of the raised store does not name P0506: $(tail -3 "$WORK/r$n-again.err")"
	[ "$(entries "$O")" = "$E0" ] || fail "release $n's refused start changed the store's entries from $E0 to $(entries "$O")"
	say "    release $n, started again on the raised store, exits $CN and writes no store entry: $(grep -F '(P0506)' "$WORK/r$n-again.err" | tail -1 | cut -c1-120)"
	CLI=$BIN
	D=$DMAIN
done
say "PASS 2.2 T0.1 L0.1 release 10 carries a release 9 store and a release 8 store forward, each in one finalize entry that writes the kinds and the controllers' declarations together (sign-in's changed, backups' added; cluster version $RA, no failed entry, volume data keeps its identity and reads backup on, 10 controllers run with no undeclared read); the older release then refuses the raised store by name (P0506) and writes nothing"

# ======================================================================================
step "4 Each shape that is declared and not built is refused at plan, by name"
start "$D"
py tenant a >"$WORK/tenant-a.json"
nx 0 apply -f "$WORK/tenant-a.json" --tenant root
py app >"$WORK/app.json"
nx 0 apply -f "$WORK/app.json" --tenant a
printf '%s' '{"username":"nextgen","password":"not-a-real-password"}' >"$WORK/target-cred"
nx 0 secret set backup-target --tenant root <"$WORK/target-cred"
rm -f "$WORK/target-cred"
nx 0 status --field last
B4=$OUT
py domain home cluster >"$WORK/c.json" && refused "$WORK/c.json" root P0104 "home.certificates:" "a domain with certificates cluster whose name is not under .internal (built since: first-fifteen-minutes slice 5)"
# who members is built (plans/first-fifteen-minutes.md, slice 7; scripts/first-admit.sh): this
# route, with no gateway, is refused for that (R0206), and not as not built (R0205).
py route web members >"$WORK/c.json" && refused "$WORK/c.json" a R0206 "web.gateway:" "a route with who members and no gateway"
nx 2 plan -f "$WORK/c.json" --tenant a
lacks "R0205" "the plan of a route with who members"
py signin s1 >"$WORK/c.json" && refused "$WORK/c.json" root P0408 "s1:" "a sign_in put by a person"
py volume restored '{"from_backup":"newest","backup":"off"}' >"$WORK/c.json" && refused "$WORK/c.json" a P0525 "restored.from_backup:" "a volume with from_backup and backup off"
py target default https://backup.example.com/nextgen >"$WORK/c.json" && refused "$WORK/c.json" a P0209 "default:" "a backup_target outside the root tenant"
py target second https://backup.example.com/nextgen >"$WORK/c.json" && refused "$WORK/c.json" root R0902 "second:" "a second backup_target (not named default)"
py target default http://backup.example.com/nextgen >"$WORK/c.json" && refused "$WORK/c.json" root R0903 "default.address:" "a backup_target whose address is not https"
py volume often '{"backup_every":"30s"}' >"$WORK/c.json" && refused "$WORK/c.json" a P0104 "often.backup_every" "a volume backed up every 30 s"
# A target that passes every check is built (plans/lose-the-machine.md, L1;
# scripts/backup-schedule.sh): its plan is no longer refused as not built.
py target default https://backup.example.com/nextgen >"$WORK/c.json"
nx 0 plan -f "$WORK/c.json" --tenant root
lacks "P0525" "the plan of a backup_target that passes every check"
HN=$(python3 -I -c 'import json; print(json.dumps({"hostnames": ["h%d.a.example.com" % i for i in range(17)]}))')
py tenant b "$HN" >"$WORK/c.json" && refused "$WORK/c.json" root P0104 "b.hostnames:" "a tenant given 17 names"
py tenant b '{"hostnames":["a.example.com","Not A Name"]}' >"$WORK/c.json" && refused "$WORK/c.json" root P0104 "b.hostnames[1]:" "a tenant given a name that is not a DNS name"
py tenant b '{"hostnames":["a.example.com","a.example.com"]}' >"$WORK/c.json" && refused "$WORK/c.json" root P0104 "b.hostnames[1]:" "a tenant given a name twice"
nx 0 status --field last
[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT"
say "PASS 2.3 L0.3 declared and not built, each refused at plan and by apply by name, the index staying $B4: a cluster domain outside .internal (P0104), a person's sign_in (P0408), volume from_backup with backup off (P0525), a backup_target outside the root (P0209), a second one (R0902), one not https (R0903), a volume backed up every 30 s (P0104), and a tenant's names: 17 of them, not a DNS name, twice (P0104); route who members is built and refused only for what it lacks (R0206 here, no R0205), and a backup_target that passes every check plans"

# ======================================================================================
step "5 What is accepted"
py tenant a '{"hostnames":["a.example.com","apps.a.example.com"],"memory":"2Gi"}' >"$WORK/tenant-a2.json"
nx 0 apply -f "$WORK/tenant-a2.json" --tenant root
nx 0 get tenant a --tenant root --field hostnames
[ "$OUT" = '["a.example.com","apps.a.example.com"]' ] || fail "tenant a's hostnames: $OUT"
HOSTS=$OUT
nx 0 get tenant a --tenant root --field memory
MEM=$OUT
case $MEM in 2Gi | 2147483648) ;; *) fail "tenant a's memory: $MEM, want 2Gi" ;; esac
say "PASS T0.2 a tenant is declared with hostnames and memory, and get shows both (hostnames $HOSTS, memory $MEM)"

py volume plain >"$WORK/plain.json"
grep -q backup "$WORK/plain.json" && fail "the volume's changeset names a backup field: $(cat "$WORK/plain.json")"
nx 0 apply -f "$WORK/plain.json" --tenant a
nx 0 get volume plain --tenant a --field backup
[ "$OUT" = on ] || fail "volume plain's backup: $OUT"
nx 0 get volume plain --tenant a --field backup_every
EVERY=$OUT
[ "$EVERY" = 86400000 ] || fail "volume plain's backup_every: $EVERY, want 86400000 (24h in ms)"
nx 0 get volume plain --tenant a --field backup_keep
[ "$OUT" = 14 ] || fail "volume plain's backup_keep: $OUT"
nx 0 get volume plain --tenant a --field from_backup
[ -z "$OUT" ] || [ "$OUT" = '""' ] || fail "volume plain's from_backup: $OUT"
say "PASS L0.2 a volume put with nothing set reads backup on, every 24h ($EVERY ms), keep 14, and nothing more had to be written (its changeset: class and size)"

"$BIN" token add --file "$TOK" --person reader1 --role reader --tenant a >/dev/null || fail "token add --role reader --tenant a"
stop
start "$D"
inlog 10 "$D.out" "enrolled: person reader1 "
ENROLLED=$(grep -F "enrolled: person reader1 " "$D.out" | tail -1)
case $ENROLLED in *"roles [reader@root/a]"*) ;; *) fail "reader1 is not enrolled with reader on root/a: $ENROLLED" ;; esac
RID=$(say "$ENROLLED" | sed -n 's/^enrolled: person reader1 \([0-9a-f-]*\),.*/\1/p')
nx 0 get tenant a --tenant root --field id
AID=$OUT
nx 0 list grant --tenant root
GR=$(say "$OUT" | grep -o "reader-$RID[^ ]*" | head -1)
[ -n "$GR" ] || fail "no grant named reader-$RID: $OUT"
nx 0 get grant "$GR" --tenant root --field role
[ "$OUT" = reader ] || fail "grant $GR's role: $OUT"
nx 0 get grant "$GR" --tenant root
need "$AID" "grant $GR, whose tenant field should be tenant a's identity"
say "the server: $ENROLLED"
say "PASS T0.3 token add --role reader --tenant a is enrolled: the store holds a grant of reader on a (grant $GR, role reader, tenant $AID)"

# ======================================================================================
step "6 A fake node at protocol version 13"
mkdir -p "$A"
fake_up() { # fake_up LOG PROTOCOLS
	NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
		--script "app=listen:8080" --protocol "$2" >>"$1" 2>&1 &
	NPID=$!
}
fake_down() {
	kill -TERM "$NPID" 2>/dev/null
	wait "$NPID" 2>/dev/null
	NPID=""
}
# A fake node offering versions 10 to P names version P's pinned schema in its hello, so its
# session speaks at most P. Neither end prints the version chosen; the session is held when the
# fake node prints "welcomed" and the node's view shows it.
for p in 13; do
	rm -f "$A/instances.json"
	fake_up "$WORK/fake.$p.log" "10-$p"
	inlog 30 "$WORK/fake.$p.log" "welcomed "
	inlog 30 "$WORK/fake.$p.log" "volume a/data attached"
	inlog 30 "$A/instances.json" '"instance"'
	[ -f "$A/instances.json" ] || fail "the fake node at $p wrote no state file"
	grep -q '"tenant"' "$A/instances.json" && fail "the fake node at $p was sent an instance's tenant: $(grep '"tenant"' "$A/instances.json")"
	[ -e "$A/orders" ] && fail "the fake node at $p was sent an order: $(cat "$A/orders")"
	ls "$A/volumes" 2>/dev/null | grep -q . || fail "the fake node at $p made no volume"
	nx 0 node "$NODE"
	need "session " "node $NODE at $p"
	say "fake-a offering 10 to $p: $(grep -F 'welcomed ' "$WORK/fake.$p.log" | tail -1); volume a/data made and attached; $(say "$OUT" | grep -F 'session ' | head -1 | sed 's/^ *//')"
	fake_down
done
# The built-in sign-in and members routes (plans/first-fifteen-minutes.md, slice 7) fill
# SignIn.built_in and Route.members, so the code below is not searched for those two: a node at
# 13 is shown to be sent neither, with a gateway that has a sign-in host, a members route and a
# public one.
printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$WORK/tsig"
nx 0 secret set tsig --tenant root <"$WORK/tsig"
rm -f "$WORK/tsig"
printf '{"changes":[
	{"op":"put","kind":"gateway","name":"gw","fields":{"node":"%s","address":"192.0.2.10","sign_in_host":"sign-in.a.example.com"}},
	{"op":"put","kind":"domain","name":"shapes","fields":{"domain":"a.example.com","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k"}}]}' "$NODE" >"$WORK/edge.json"
nx 0 apply -f "$WORK/edge.json" --tenant root
printf '{"changes":[
	{"op":"put","kind":"route","name":"web","fields":{"host":"web.a.example.com","to":"app","port":8080,"gateway":"gw"}},
	{"op":"put","kind":"route","name":"open","fields":{"host":"open.a.example.com","to":"app","port":8080,"who":"public","gateway":"gw"}}]}' >"$WORK/routes.json"
nx 0 apply -f "$WORK/routes.json" --tenant a
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
	--script "app=listen:8080" --protocol 10-13 --test-sign-ins-out "$WORK/sign-ins.13.json" >>"$WORK/fake.13b.log" 2>&1 &
NPID=$!
inlog 30 "$WORK/fake.13b.log" "route a/open open.a.example.com"
end=$((SECONDS + 30))
until cat "$D.out" "$D.err" | grep -qF "route a/web (web.a.example.com, who members) on gateway gw is not sent to node $NODE"; do
	[ "$SECONDS" -ge "$end" ] && fail "the server does not say it withholds route web from node $NODE at 13: $(tail -3 "$D.err")"
	sleep 0.2
done
sleep 1
grep -F "route a/web" "$WORK/fake.13b.log" && fail "the fake node at 13 was sent the members route web"
[ -s "$WORK/sign-ins.13.json" ] || fail "the fake node at 13 wrote no sign-ins file"
grep -qF "built_in" "$WORK/sign-ins.13.json" && fail "the fake node at 13 was sent a built-in sign-in: $(cat "$WORK/sign-ins.13.json")"
say "fake-a at 13, with gateway gw's sign-in host and routes web (members) and open (public): sent $(grep -F 'route a/open' "$WORK/fake.13b.log" | tail -1 | sed 's/^ *//'), and not route web nor any built-in sign-in (sign-ins sent: $(cat "$WORK/sign-ins.13.json"))"
say "the server: $(cat "$D.out" "$D.err" | grep -F 'route a/web (web.a.example.com, who members)' | tail -1 | sed 's/^.*node '"$NODE"': //')"
fake_down
# The slices that build these fields now fill them (the node takes a backup, a tenant's CPU
# share, the gateway's built-in sign-in), so the search of the code for a filled field is gone:
# the fake node held to version 13, above, is the check that an older node is sent none.
say "PASS 2.4 L0.4 a fake node held to version 13 holds a session against release 10 and is sent nothing version 14 adds: no instance's tenant, no backup or restore order, no members route and no built-in sign-in (the pins of versions 10 to 13 are unmoved, step 1)"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
stop
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(head -3 "$NEXTGEN_READ_CHECK")"

# ======================================================================================
if [ "${SHAPES_SCRIPTS:-1}" = 1 ]; then
	step "7 stage1.sh and groups.sh fake, against this binary"
	# run_script NAME ENV... -- COMMAND...: one script with NEXTGEN set to this binary; its last
	# PASS line, or its SKIP line, is printed.
	ran=""
	run_script() {
		local name=$1 log=$WORK/script-$1.log t
		shift
		t=$SECONDS
		(cd "$ROOT" && env NEXTGEN="$BIN" "$@") >"$log" 2>&1 || fail "$name failed after $((SECONDS - t)) s: $(tail -5 "$log")"
		if grep -q '^SKIP' "$log" && ! grep -q '^PASS' "$log"; then
			say "  $name: $(grep '^SKIP' "$log" | tail -1)"
			return 1
		fi
		say "  $name ($((SECONDS - t)) s): $(grep '^PASS' "$log" | tail -1)"
		ran="$ran $name"
	}
	run_script stage1.sh bash scripts/stage1.sh
	# Without its release 8 store: step 3 shows release 10 refusing one.
	run_script groups.sh env GROUPS_NO_R8=1 bash scripts/groups.sh fake
	if [ "$ran" = " stage1.sh groups.sh" ]; then
		say "PASS 2.5 T0.4 scripts/stage1.sh and the fake node steps of scripts/groups.sh pass on release 10 (the gate runs the rest)"
	else
		say "SKIP 2.5: only${ran:- none} ran to a PASS line; the rest skipped (above)"
	fi
else
	say ""
	say "SKIP step 7 (SHAPES_SCRIPTS=0): stage1.sh and groups.sh fake are not run"
fi

PASSED=1
say ""
say "PASS all steps"
