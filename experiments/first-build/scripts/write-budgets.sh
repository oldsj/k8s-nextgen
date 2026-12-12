#!/usr/bin/env bash
# Per-tenant write budgets (plans/write-budgets.md), shown end to end on a fresh
# store with a fake node. Step 1 is slice 1: every entry the store applies is
# charged to one tenant, its size in the log plus 1 KiB, and a tenant reads what
# it was charged. Step 2 is slice 2: a write budget on a tenant's people's and
# agents' writes, refused at admission with Q0102 while its level is at or below
# zero, and checked from the log by debug budgets. Step 3 is slice 3: the budget
# along the tenant tree, P0605, usage in pages, the allowance that bounds what a
# spent level never refuses (Q0104), a kill -9, and a spent tenant that gives a
# child a budget, writes through it and removes it, again and again. It needs bash 3.2 and no jq or curl,
# works in a fresh temporary directory, prints each step's result, and on any
# failure prints the step and exits 1.
#
#   scripts/write-budgets.sh
#   NEXTGEN=/path/to/nextgen scripts/write-budgets.sh   # a prebuilt binary
#   STEPS="1" scripts/write-budgets.sh                  # only these steps (default: 1 2 3)
#   NEXTGEN_WB_BASE=/path/to/older scripts/write-budgets.sh # sub-step 1.8's older binary
#   NEXTGEN_WB_R4=/path/to/release4 scripts/write-budgets.sh # sub-step 2.8's release 4 binary
#
# Sub-step 1.8 needs a binary from before usage was counted: NEXTGEN_WB_BASE, or
# one built from commit d448e69 with git archive (BASE_REF to choose another).
# Sub-step 1.9 builds one more binary, an overlay of this tree, with go build.
#
# Tenant root/quiet applies two workloads; tenant root/loop is the runaway
# writer: six workloads, each deleted and put again every 5 s for 60 s. The
# server and the fake node run at the time scale of the other scripts, 10; the
# churn runs in real time, 60 s. The server closes a log segment at 64 KiB and
# takes a log snapshot every 200 entries, so the run seals segments, takes
# snapshots, and sub-step 1.5 rebuilds from a snapshot.
#
# What the script relies on from nextgen, beyond scripts/referrers.sh's list:
#   - `usage --tenant T` prints "usage of PATH and the tenants below it, read at
#     index I", then "counted from index F; each entry is charged its size in
#     the log plus 1024 bytes", then for T and each tenant below it with a
#     charge: "tenant PATH (STATE)", then per share "  SHARE: N entries, B
#     bytes" and its heaviest actors, "    ACTOR: N entries, B bytes".
#   - `load --churn N --every D --duration D --prefix P` prints "cycles N".
#   - `log read` prints one JSON object per line; a normal entry's has "bytes",
#     its payload's length, before "entry", and a changeset's entry has
#     "cs":{"id":"...","t":"TENANT".
#   - `status --field F` prints one figure: db_bytes, wal_bytes,
#     log_live_bytes, log_sealed_bytes, snapshot_bytes.
#   - `debug conformance` prints "ok usage".
#   - `usage --tenant T --json` prints the reply indented by two spaces: each
#     tenant's "id" at six spaces, each share's "share" and "others" at ten,
#     each named actor's "id", "entries" and "bytes" at fourteen; "index" at two.
#   - in `log read`, an entry's JSON begins with "v", "gen", "time", "running"
#     and "type"; a changeset's "cs", an approval's "ap" and a decision's "dec"
#     begin with "id" and "t", then "w" and "agent", or "target" and "c"; a
#     bootstrap's or finalize's first row has "w".
#   - a server of this build refuses a store an earlier release made before
#     usage was counted at start, before serving: since release 8 with "(P0512)"
#     in its error, "does not bring this store forward from cluster version 4"
#     and "nothing is written", for the placement's copies, which is asked
#     before usage (sub-step 1.8); and a store a build of this release made
#     without the usage tables with "(P0521)" and "this store was made before
#     usage was counted: its database has no usage tables" (sub-step 1.9).
#   - a build of this tree by `go build -overlay` whose store makes no usage
#     tables at its bootstrap (store/usage.go's "case e.Type !=
#     entry.Bootstrap:") and does not ask for them (admission/usage.go's "case
#     u.From.I == 0:", "case u.From.I != bootstrap:" and "if !bg.Kept {")
#     passes `debug seed --check`.
#   - `usage` prints, for a tenant with a write budget, "  write budget
#     (changes): R bytes a minute, C at most; level now L bytes"; with --json,
#     the budget's "rate", "level", "above_in_ms" and "running" at ten spaces,
#     after its tenant's "tenant" at six.
#   - a refused write prints "error[Q0102] tenant PATH has spent its write
#     budget: its level is L bytes, refilling at R bytes a minute", then
#     "this changeset would be charged about N bytes" when refused in its turn,
#     and "retry after N ms"; `load` prints "first refusal Q0102: ..." when it
#     met more than one code.
#   - `debug budgets --dir D` prints "budgets ok: no violation", and per tenant
#     "tenant NAME (ID): rate R bytes a minute; level L bytes at running T ms,
#     as the store holds it", "  charged to its level: N refusable entries, B
#     bytes, from running T0 to T1 ms; ..." and "  the largest burst ...: the
#     largest refusable entry E: ...".
#   - a release 4 server refuses a release 5 store at start with "(P0506)".
#   - step 3: `usage` prints "  draws on the budget of PATH" first among a
#     tenant's budget lines, "    its budget is B bytes a minute; the budgets
#     below it hold H of it", and ", spent: it refills at nothing" for a level
#     at a rate of 0; with --json, "visited" and "next" at two spaces, and a
#     budget's "held" at ten; `usage --limit N --after ID` pages, printing
#     "truncated: this page visited N tenants; the next page: --after ID". A
#     refused write names "a write in PATH draws on the budget of PATH". P0605
#     says "tenant PATH has a write budget of B bytes (K KiB) a minute" and
#     "would total T bytes (K KiB)". The allowance's refusal says "error[Q0104]
#     tenant PATH has spent its write budget's allowance for deletes and child
#     budgets". debug
#     budgets prints, for a top, "  as a top, PATH and every tenant below it:
#     N refusable entries, B bytes; the largest burst over its budget R bytes a
#     minute times its span: X bytes; the bound, ...: Y bytes", and for a tenant
#     "  never refused and charged to its allowance: ..." and "  the largest
#     burst of never-refused charges ...: X bytes; the bound, ...: Y bytes".
#
# Step 2 runs the server at the same time scale, 10. The scale divides the
# stage 2 timings only; the running clock a budget refills on passes at the
# rate of wall time whatever the scale, so the budget's figures are real time.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/write-budgets.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
BASE=${NEXTGEN_WB_BASE:-}
BASE_REF=${BASE_REF:-d448e69}
# Sub-step 2.8's release 4 binary: NEXTGEN_WB_R4, or one built from R4_REF.
R4_REF=${R4_REF:-8a4ac8f}
# The main store's log: a segment closed at 64 KiB, a log snapshot every 200
# entries, so segments are sealed and snapshots taken within the run.
LOGFLAGS="--log-segment-bytes 65536 --snapshot-every 200"
STEPS=${STEPS:-"1 2 3"}
SCALE=10
NODE=fake-a
FPID=""
STEP=""
PID=""
D=$WORK/main
TOK=$WORK/tokens

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a nested read of the store was reported: $NEXTGEN_READ_CHECK" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM

export NEXTGEN_READ_CHECK=$WORK/nested-reads
nested_reads() {
	[ -s "$NEXTGEN_READ_CHECK" ] || return 0
	say "FAIL: a nested read of the store, by call site:" >&2
	sort -u "$NEXTGEN_READ_CHECK" >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
stopfake() {
	[ -n "$FPID" ] || return 0
	kill -CONT "$FPID" 2>/dev/null
	kill -9 "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
}
MAINPID=""
cleanup() {
	stopfake
	if [ -n "$MAINPID" ] && [ "$MAINPID" != "$PID" ]; then
		kill -9 "$MAINPID" 2>/dev/null
		wait "$MAINPID" 2>/dev/null
	fi
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start DIR [ARGS...]: start a server ($SBIN, else $BIN) with the test hooks
# on, at the script's time scale, on a port it picks, and wait until it is ready.
start() {
	local dir=$1 i=0
	shift
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "${SBIN:-$BIN}" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" --time-scale "$SCALE" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
}
stop() {
	kill -TERM "$PID"
	wait "$PID" || fail "server did not stop cleanly"
	PID=""
}
# fake: run the fake node against the server; every workload runs.
fake() {
	mkdir -p "$WORK/fake"
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$WORK/fake" --time-scale "$SCALE" >>"$WORK/fake/log" 2>&1 &
	FPID=$!
}

# nt TOKEN WANT ARGS...: run a client command against $D with TOKEN. Its output
# is in $OUT. Fails unless it exits WANT ("any" takes every exit code). nx is nt
# with the owner's token.
OUT=""
CODE=0
nt() {
	local tok=$1 want=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT"
	fi
}
nx() { nt "$TOKEN_owner" "$@"; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
at() {
	nx 0 apply -f "$1" --tenant "$2"
	need committed "$1"
}
# untiltok SECONDS TOKEN ARGS...: run a client command with TOKEN until it exits 0.
untiltok() {
	local n=$(($1 * 10)) tok=$2
	shift 2
	until nt "$tok" any "$@" && [ "$CODE" = 0 ]; do
		n=$((n - 1))
		[ $n -le 0 ] && fail "nextgen $* did not succeed in time: $OUT"
		sleep 0.1
	done
}
# body: $OUT without its first line, the read's index.
body() { say "$OUT" | sed 1d; }
# share TENANT SHARE FIGURE: from a usage reply in $OUT, the share's entries or
# bytes in that tenant's block; 0 if it has none.
share() {
	say "$OUT" | awk -v t="tenant $1 " -v s="  $2: " -v f="$3" '
		index($0, "tenant ") == 1 { in_t = (index($0, t) == 1); next }
		in_t && index($0, s) == 1 {
			sub(/^ *[a-z]+: /, ""); split($0, a, /[ ,]+/)
			print (f == "entries" ? a[1] : a[3]); found = 1; exit
		}
		END { if (!found) print 0 }'
}
# settle TENANT: read the tenant's usage until two reads 2 s apart agree, then
# leave the reply in $OUT and its body in $SETTLED.
SETTLED=""
settle() {
	local n=0 prev=""
	while :; do
		nx 0 usage --tenant "$1"
		SETTLED=$(body)
		[ "$SETTLED" = "$prev" ] && return 0
		prev=$SETTLED
		n=$((n + 1))
		[ $n -gt 30 ] && fail "the usage of $1 still moves after 60 s: $OUT"
		sleep 2
	done
}
fig() { nx 0 status --field "$1"; say "$OUT"; }
number() { case $1 in '' | *[!0-9]*) fail "$2 is not a number: \"$1\"" ;; esac; }
integer() { case ${1#-} in '' | *[!0-9]*) fail "$2 is not an integer: \"$1\"" ;; esac; }
sizes() {
	local f v line=""
	for f in db_bytes wal_bytes log_live_bytes log_sealed_bytes snapshot_bytes; do
		v=$(fig "$f")
		number "$v" "status --field $f"
		line="$line $f $v"
	done
	say "${line# }"
}
# logsize: the log's bytes from a sizes line.
logsize() { say "$1" | awk '{print $6 + $8}'; }
# wl NAME...: a changeset of busybox workloads.
wl() {
	local sep="" n
	printf '{"changes": ['
	for n in "$@"; do
		printf '%s{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37"}}' "$sep" "$n"
		sep=", "
	done
	printf ']}\n'
}

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 4 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
[ -n "$TOKEN_owner" ] || fail "token add printed no token"
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_node" ] || fail "token add --node $NODE printed no token"

STEP="setup"
# shellcheck disable=SC2086
start "$D" $LOGFLAGS
printf '%s\n' '{"changes": [' \
	'  {"op": "put", "kind": "tenant", "name": "quiet", "fields": {"description": "made by scripts/write-budgets.sh"}},' \
	'  {"op": "put", "kind": "tenant", "name": "loop", "fields": {"description": "made by scripts/write-budgets.sh"}}]}' >"$WORK/tenants.json"
at "$WORK/tenants.json" root
fake
nx 0 get tenant quiet --tenant root --field id
QUIET=$OUT
TOKEN_quiet=$("$BIN" token add --file "$TOK" --person quinn --role admin --tenant quiet | tail -1) || fail "token add quinn"
untiltok 20 "$TOKEN_quiet" list workload --tenant quiet

if wants 1; then
	step "1. Usage: every entry charged to one tenant, read by the tenant"
	SIZES0=$(sizes)
	wl q1 >"$WORK/q1.json"
	wl q2 >"$WORK/q2.json"
	at "$WORK/q1.json" quiet
	at "$WORK/q2.json" quiet
	settle quiet
	QUIET_U=$SETTLED
	say "$OUT"
	N=$(share root/quiet changes entries)
	B=$(share root/quiet changes bytes)
	[ "$N" -ge 2 ] || fail "usage --tenant quiet shows $N entries in changes, want 2 or more: $OUT"
	need "    owner: " "usage --tenant quiet"
	# The log, read from its files beside the server: each changeset of quiet's,
	# its payload's length.
	"$BIN" log read --dir "$D" >"$WORK/log.json" 2>"$WORK/log.err" || fail "log read: $(tail -3 "$WORK/log.err")"
	grep "\"cs\":{\"id\":\"[0-9a-f-]*\",\"t\":\"$QUIET\"" "$WORK/log.json" | sed -n 's/^{"bytes":\([0-9]*\),.*/\1/p' >"$WORK/quiet.bytes"
	LN=$(wc -l <"$WORK/quiet.bytes" | tr -d ' ')
	LB=$(awk '{s += $1 + 1024} END {print s + 0}' "$WORK/quiet.bytes")
	[ "$LN" = "$N" ] || fail "the log holds $LN changesets of quiet, usage shows $N entries: $OUT"
	[ "$LB" = "$B" ] || fail "the log's changesets of quiet come to $LB bytes with 1 KiB each, usage shows $B: $OUT"
	say "1. quiet applied q1 and q2: usage shows $N entries and $B bytes in changes under owner; the log's $LN changesets of quiet are $(tr '\n' ' ' <"$WORK/quiet.bytes")bytes, plus 1024 each: $LB"
	say "PASS 1.1"

	i=0
	NAMES=""
	while [ $i -lt 6 ]; do NAMES="$NAMES c-$i"; i=$((i + 1)); done
	# shellcheck disable=SC2086
	wl $NAMES >"$WORK/loop.json"
	at "$WORK/loop.json" loop
	settle loop
	U1=$SETTLED
	OUT=$U1
	C1=$(share root/loop changes entries)
	CB1=$(share root/loop changes bytes)
	D1=$(share root/loop decisions entries)
	DB1=$(share root/loop decisions bytes)
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" load --tenant loop --churn 6 --every 5s --duration 60s --prefix c --dir "$D" >"$WORK/churn.out" 2>&1 || fail "load --churn: $(tail -5 "$WORK/churn.out")"
	cat "$WORK/churn.out"
	CYCLES=$(sed -n 's/^cycles \([0-9]*\)$/\1/p' "$WORK/churn.out")
	[ -n "$CYCLES" ] && [ "$CYCLES" -gt 0 ] || fail "load --churn reports no cycles: $(cat "$WORK/churn.out")"
	grep -q '^other errors 0$' "$WORK/churn.out" || fail "load --churn met errors: $(cat "$WORK/churn.out")"
	settle loop
	U2=$SETTLED
	SIZES2=$(sizes)
	nx 0 usage --tenant root
	say "$OUT"
	need "tenant root/loop (live)" "usage --tenant root"
	DS=$(say "$OUT" | awk '/^tenant root\/loop /{t=1; next} /^tenant /{t=0} t' | awk '/^  decisions: /{d=1; next} /^  [a-z]+: /{d=0} d')
	[ "$(share root/loop changes entries)" -gt 0 ] || fail "usage --tenant root lists no changes share for loop: $OUT"
	[ "$(share root/loop decisions entries)" -gt 0 ] || fail "usage --tenant root lists no decisions share for loop: $OUT"
	case $DS in *"    controller:instances: "*) ;; *) fail "controller:instances is not among loop's heaviest in decisions: $OUT" ;; esac
	ROOT_U=$OUT
	nx 0 usage --tenant quiet
	[ "$(body)" = "$QUIET_U" ] || fail "quiet's usage moved while loop churned: before, $QUIET_U; after, $(body)"
	OUT=$ROOT_U
	say "2. $CYCLES cycles of load --churn 6 --every 5s --duration 60s in loop; usage --tenant root lists loop with changes and decisions, controller:instances among the heaviest in decisions; quiet's usage did not move"
	say "PASS 1.2"

	OUT=$U2
	C2=$(share root/loop changes entries)
	CB2=$(share root/loop changes bytes)
	D2=$(share root/loop decisions entries)
	DB2=$(share root/loop decisions bytes)
	say "3. one cycle's cost in loop, over $CYCLES cycles (usage after the churn less usage before it, divided by the cycles):"
	say "$C2 $C1 $CB2 $CB1 $CYCLES" | awk '{printf "   changes:   %.2f entries, %.0f bytes a cycle (%d entries, %d bytes in all)\n", ($1-$2)/$5, ($3-$4)/$5, $1-$2, $3-$4}'
	say "$D2 $D1 $DB2 $DB1 $CYCLES" | awk '{printf "   decisions: %.2f entries, %.0f bytes a cycle (%d entries, %d bytes in all)\n", ($1-$2)/$5, ($3-$4)/$5, $1-$2, $3-$4}'
	DELS=$(sed -n 's/^deletes \([0-9]*\), puts \([0-9]*\),.*/\1/p' "$WORK/churn.out")
	PUTS=$(sed -n 's/^deletes \([0-9]*\), puts \([0-9]*\),.*/\2/p' "$WORK/churn.out")
	[ $((C2 - C1)) = $((DELS + PUTS)) ] || fail "loop was charged $((C2 - C1)) changes for $DELS deletes and $PUTS puts"
	# A cycle is a delete and a put. The delete costs at least the retirement's
	# tombstone; the put at least an instance placed and an outcome; at most 8,
	# the plan's upper estimate, two an instance's place and end, two outcomes,
	# the tombstone and room for three more (an outcome rewritten, a retry).
	[ $((D2 - D1)) -ge $((3 * CYCLES)) ] && [ $((D2 - D1)) -le $((8 * CYCLES)) ] || fail "loop was charged $((D2 - D1)) decisions for $CYCLES cycles, outside 3 to 8 a cycle"
	say "   asserted: changes exactly the $DELS deletes and $PUTS puts load committed; decisions from 3 to 8 a cycle"
	say "PASS 1.3"

	nt "$TOKEN_quiet" 0 usage --tenant quiet
	need "tenant root/quiet (live)" "quiet's usage --tenant quiet"
	[ "$(share root/quiet changes entries)" = "$N" ] || fail "quiet's token reads other figures for quiet than the owner's: $OUT"
	nt "$TOKEN_quiet" 1 usage --tenant loop
	LOOPANS=$OUT
	for t in nosuch quiet/nosuch root; do
		nt "$TOKEN_quiet" 1 usage --tenant "$t"
		[ "$OUT" = "$LOOPANS" ] || fail "quiet's token asking for loop reads \"$LOOPANS\"; asking for $t, \"$OUT\""
	done
	case $LOOPANS in "error[H0101] not found: "*) ;; *) fail "quiet's token asking for loop reads $LOOPANS" ;; esac
	say "4. quiet's token reads its own usage; asking for loop, for the missing root/nosuch and root/quiet/nosuch, and for root, it reads the same words: $LOOPANS"
	say "PASS 1.4"

	# A kill -9 once nothing more is written: the fake stopped, and the last
	# index still for 3 s.
	stopfake
	n=0
	prev=""
	while :; do
		nx 0 status --field last
		[ "$OUT" = "$prev" ] && break
		prev=$OUT
		n=$((n + 1))
		[ $n -gt 40 ] && fail "the log still grows 2 min after the fake stopped"
		sleep 3
	done
	nx 0 usage --tenant root
	BEFORE=$(body)
	I0=$(say "$OUT" | sed -n '1s/.*read at index [0-9]*\.\([0-9]*\)$/\1/p')
	kill -9 "$PID"
	wait "$PID" 2>/dev/null
	PID=""
	n0=$(wc -l <"$D.out")
	# shellcheck disable=SC2086
	start "$D" $LOGFLAGS --db-check rebuild
	grep -q "rebuilding" "$D.err" || fail "the server did not rebuild its database: $(tail -3 "$D.err")"
	RB=$(tail -n +$((n0 + 1)) "$D.out" | grep '^rebuilt from snapshot ')
	[ -n "$RB" ] || fail "the server did not rebuild from a log snapshot: $(tail -n +$((n0 + 1)) "$D.out")"
	nx 0 usage --tenant root
	I1=$(say "$OUT" | sed -n '1s/.*read at index [0-9]*\.\([0-9]*\)$/\1/p')
	[ "$(body)" = "$BEFORE" ] || fail "usage before kill -9: $BEFORE; after the rebuild: $OUT"
	# A new leader appends an empty entry, with no payload: nothing is charged.
	EMPTY=0
	if [ "$I1" != "$I0" ]; then
		"$BIN" log read --dir "$D" --from $((I0 + 1)) --to "$I1" >"$WORK/after.json" 2>&1 || fail "log read: $(cat "$WORK/after.json")"
		grep -q '"bytes":' "$WORK/after.json" && fail "entries $((I0 + 1)) to $I1, after the restart, have payloads: $(cat "$WORK/after.json")"
		EMPTY=$(wc -l <"$WORK/after.json" | tr -d ' ')
	fi
	NEXTGEN_READ_CHECK=$WORK/conformance.nested "$BIN" debug conformance --dir "$WORK/conformance" >"$WORK/conformance.out" 2>"$WORK/conformance.err" || fail "debug conformance: $(tail -5 "$WORK/conformance.out") $(tail -5 "$WORK/conformance.err")"
	grep -qx "ok usage" "$WORK/conformance.out" || fail "debug conformance does not print ok usage: $(cat "$WORK/conformance.out")"
	say "5. kill -9 at index $I0, then a start that rebuilt the database ($RB): usage --tenant root prints the same figures, read at index $I1 past $EMPTY empty entries of the new term; debug conformance prints ok usage"
	say "PASS 1.5"

	say "   at sub-step 1:       $SIZES0"
	say "   after the churn:     $SIZES2"
	[ "$(logsize "$SIZES2")" -gt "$(logsize "$SIZES0")" ] || fail "the log did not grow: $SIZES0, then $SIZES2"
	SEALED=$(say "$SIZES2" | awk '{print $8}')
	SNAPS=$(say "$SIZES2" | awk '{print $10}')
	[ "$SEALED" -gt 0 ] || fail "no sealed segment after the churn: $SIZES2"
	[ "$SNAPS" -gt 0 ] || fail "no log snapshot after the churn: $SIZES2"
	say "6. status prints each size as a number; the log, live and sealed, grew from $(logsize "$SIZES0") to $(logsize "$SIZES2") bytes; after the churn $SEALED bytes are sealed and the log snapshots hold $SNAPS"
	say "PASS 1.6"

	# Every row, from the log alone. The plan's rule, written here apart from
	# the store's: a changeset or approval to its tenant under its agent, else
	# its writer, in changes; a decision to its tenant, the root for the zero
	# identity, under its controller, in decisions; the bootstrap and a finalize
	# to the root under their first row's writer, in changes. Each entry is
	# charged its "bytes" plus 1024. Read at the usage reply's index. Three
	# lists are compared: each share's total ("S tenant share entries bytes"),
	# each share's count of actors ("N tenant share actors"), and each actor's
	# row ("A tenant share actor entries bytes"). The reply names at most three
	# actors a share; with the count and the total equal, every named row must
	# be the log's, and where no actor is left unnamed the rows are all of them.
	nx 0 usage --tenant root --json
	say "$OUT" >"$WORK/usage.json"
	UI=$(sed -n 's/^  "index": "[0-9]*\.\([0-9]*\)",$/\1/p' "$WORK/usage.json")
	[ -n "$UI" ] || fail "usage --json has no index: $OUT"
	ROOTID=$(awk '/^      "tenant": "root",$/ {r = 1; next} r && /^      "id": / {gsub(/[",]/, "", $2); print $2; exit}' "$WORK/usage.json")
	[ -n "$ROOTID" ] || fail "usage --json has no id for root: $OUT"
	awk '
		function v(x) { gsub(/[",]/, "", x); return x }
		function share() { if (sh != "") print "N", t, sh, named + others; sh = "" }
		/^      "id": / { share(); t = v($2) }
		/^          "share": / { share(); sh = v($2); named = 0; others = 0 }
		/^          "entries": / { se = v($2) }
		/^          "bytes": / { print "S", t, sh, se, v($2) }
		/^          "others": / { others = v($2) }
		/^              "id": / { a = v($2) }
		/^              "entries": / { e = v($2) }
		/^              "bytes": / { print "A", t, sh, a, e, v($2); named++ }
		END { share() }
	' "$WORK/usage.json" | sort >"$WORK/rows.usage"
	"$BIN" log read --dir "$D" --to "$UI" >"$WORK/log.json" 2>"$WORK/log.err" || fail "log read: $(tail -3 "$WORK/log.err")"
	awk -v root="$ROOTID" '
		function val(str, key,   i, r) {
			i = index(str, "\"" key "\":\"")
			if (i == 0) return ""
			r = substr(str, i + length(key) + 4)
			return substr(r, 1, index(r, "\"") - 1)
		}
		index($0, "{\"bytes\":") == 1 {
			n = substr($0, 10); n = substr(n, 1, index(n, ",") - 1)
			en = substr($0, index($0, "\"entry\":{"))
			ty = val(en, "type")
			if (ty == "changeset" || ty == "approval") {
				o = substr(en, index(en, (ty == "changeset" ? "\"cs\":{" : "\"ap\":{")))
				o = substr(o, 1, index(o, "}"))
				t = val(o, "t"); a = val(o, "agent"); if (a == "") a = val(o, "w"); sh = "changes"
			} else if (ty == "decision") {
				o = substr(en, index(en, "\"dec\":{")); o = substr(o, 1, index(o, "}"))
				t = val(o, "t"); a = val(o, "c"); sh = "decisions"
			} else if (ty == "bootstrap" || ty == "finalize") {
				t = root; a = val(substr(en, index(en, "\"rows\":[{")), "w"); sh = "changes"
			} else {
				print "an entry of type " ty " at " $0 > "/dev/stderr"; exit 1
			}
			if (t == "" || t == "00000000-0000-0000-0000-000000000000") t = root
			k = t " " sh " " a; c[k]++; s[k] += n + 1024; m++
		}
		END {
			for (k in c) {
				print "A", k, c[k], s[k]
				split(k, f, " "); sk = f[1] " " f[2]; se[sk] += c[k]; sb[sk] += s[k]; na[sk]++
			}
			for (sk in se) { print "S", sk, se[sk], sb[sk]; print "N", sk, na[sk] }
			print m > "/dev/stderr"
		}
	' "$WORK/log.json" 2>"$WORK/log.count" | sort >"$WORK/rows.log"
	number "$(cat "$WORK/log.count")" "the log sum's count of entries ($(head -3 "$WORK/log.count"))"
	nx 0 status --field failed_entries
	[ "$OUT" = 0 ] || fail "$OUT failed entries: they are in the log and charged to no one, so the sum would not match"
	grep -v '^A ' "$WORK/rows.usage" >"$WORK/totals.usage"
	grep -v '^A ' "$WORK/rows.log" >"$WORK/totals.log"
	if ! cmp -s "$WORK/totals.usage" "$WORK/totals.log"; then
		fail "usage --tenant root's share totals or actor counts differ from the log's sum (< usage, > log): $(diff "$WORK/totals.usage" "$WORK/totals.log" | grep '^[<>]' | tr '\n' ';')"
	fi
	grep '^A ' "$WORK/rows.usage" >"$WORK/named.usage"
	grep '^A ' "$WORK/rows.log" >"$WORK/named.log"
	NOTLOG=$(comm -23 "$WORK/named.usage" "$WORK/named.log" | tr '\n' ';')
	[ -z "$NOTLOG" ] || fail "usage --tenant root names rows the log's sum does not give: $NOTLOG"
	NA=$(wc -l <"$WORK/named.usage" | tr -d ' ')
	LA=$(wc -l <"$WORK/named.log" | tr -d ' ')
	say "7. usage --tenant root at index $UI against the sum over log read of each entry's bytes plus 1024, by tenant, share and actor, for the $(cat "$WORK/log.count") entries with a payload up to that index, with no failed entry: $(grep -c '^S ' "$WORK/totals.usage") share totals and actor counts equal; the $NA actor rows the reply names, of the log's $LA, equal"
	say "PASS 1.7"

	# 8. A store an earlier release made before usage was counted (release 4, BASE_REF): this
	# build refuses it at start, before serving and before it writes an entry, and the binary
	# that made it opens it again. Since release 8 the refusal is for the placement's copies
	# (P0512), which is asked before usage, so this sub-step no longer reaches the usage
	# guard: sub-step 1.9 does (P0521). A build that fails: one that serves the store, or
	# writes an entry to it before it refuses.
	if [ -z "$BASE" ]; then
		TOP=$(cd "$ROOT" && git rev-parse --show-toplevel 2>/dev/null) || fail "not in a git checkout; give NEXTGEN_WB_BASE"
		mkdir -p "$WORK/basesrc"
		(cd "$TOP" && git archive "$BASE_REF" experiments/first-build) | tar -x -C "$WORK/basesrc" || fail "git archive $BASE_REF"
		(cd "$WORK/basesrc/experiments/first-build" && nice -n 19 go build -p 4 -o "$WORK/nextgen-base" ./cmd/nextgen) || fail "go build at $BASE_REF"
		rm -rf "$WORK/basesrc"
		BASE=$WORK/nextgen-base
	fi
	MAINPID=$PID
	O=$WORK/old
	SBIN=$BASE start "$O"
	DMAIN=$D
	D=$O
	at "$WORK/tenants.json" root
	D=$DMAIN
	stop
	SBIN=""
	E0=$("$BIN" log read --dir "$O" | grep -c '"entry":')
	n0=$(wc -l <"$O.err")
	rm -f "$O/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$O" --tokens "$TOK" --secret-key "$O.secrets.key" --time-scale "$SCALE" >>"$O.out" 2>>"$O.err" &
	PID=$!
	i=0
	while kill -0 "$PID" 2>/dev/null; do
		[ -f "$O/nextgen.addr" ] && fail "this build opened the API on a store made before usage was counted"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "this build neither served nor exited within 30 s on a store made before usage was counted"
		sleep 0.1
	done
	wait "$PID"
	C8=$?
	PID=""
	[ "$C8" != 0 ] || fail "this build exited 0 on a store made before usage was counted"
	REF=$(tail -n +$((n0 + 1)) "$O.err" | grep '(P0512)')
	[ -n "$REF" ] || fail "the refusal does not name P0512: $(tail -n +$((n0 + 1)) "$O.err")"
	case $REF in *"does not bring this store forward from cluster version 4"*"nothing is written"*) ;; *) fail "the refusal is not release 8's for a cluster version 4 store: $REF" ;; esac
	E1=$("$BIN" log read --dir "$O" | grep -c '"entry":')
	[ "$E1" = "$E0" ] || fail "the refused start changed the store's entries from $E0 to $E1"
	SBIN=$BASE start "$O"
	D=$O
	nx 0 get tenant loop --tenant root --field id
	D=$DMAIN
	stop
	SBIN=""
	PID=$MAINPID
	MAINPID=""
	say "8. a store made by the binary before usage was counted ($BASE_REF, release 4), cleanly stopped, is refused by this build at start, exit $C8, before serving, its $E0 store entries unchanged, for the placement's copies (asked before usage since release 8); that binary opens it again:"
	say "   $REF"
	say "PASS 1.8"

	# 9. A store a build of this release made without the usage tables: an overlay of this
	# tree whose store makes no usage or budget tables at its bootstrap and does not ask for
	# them at start, as a build from before usage was counted did. Its kinds, copies and
	# controller declarations are this tree's (its debug seed --check passes), so no other
	# refusal comes first. This build refuses its store at start, before serving, with P0521,
	# its entries unchanged, and the overlay build opens it again. A build that fails: one
	# that does not ask whether usage counts from the bootstrap serves the store, and its
	# usage and write budgets leave out every entry the store holds.
	OVU=$WORK/overlay-usage
	SU=$ROOT/internal/store/usage.go
	AU=$ROOT/internal/admission/usage.go
	mkdir -p "$OVU"
	sed 's/case e.Type != entry.Bootstrap:/case true:/' "$SU" >"$OVU/store-usage.go"
	sed -e 's/case u.From.I == 0:/case u.From.I == 0 \&\& false:/' -e 's/case u.From.I != bootstrap:/case u.From.I != bootstrap \&\& false:/' \
		-e 's/if !bg.Kept {/if !bg.Kept \&\& false {/' "$AU" >"$OVU/admission-usage.go"
	[ "$(diff "$SU" "$OVU/store-usage.go" | grep -c '^>')" = 1 ] || fail "the usage overlay did not change store/usage.go's bootstrap case: it is not as expected"
	[ "$(diff "$AU" "$OVU/admission-usage.go" | grep -c '^>')" = 3 ] || fail "the usage overlay did not change admission/usage.go's three checks: it is not as expected"
	printf '{"Replace": {"%s": "%s", "%s": "%s"}}\n' "$SU" "$OVU/store-usage.go" "$AU" "$OVU/admission-usage.go" >"$OVU/usage.json"
	(cd "$ROOT" && nice -n 19 go build -p 2 -overlay "$OVU/usage.json" -o "$WORK/nextgen-nousage" ./cmd/nextgen) >"$OVU/build.txt" 2>&1 ||
		fail "the usage overlay build failed: $(cat "$OVU/build.txt")"
	UB=$WORK/nextgen-nousage
	OUT=$("$UB" debug seed --check 2>&1) || fail "the usage overlay's debug seed --check failed, so its seed is not this tree's: $OUT"
	MAINPID=$PID
	U=$WORK/nousage
	SBIN=$UB start "$U"
	DMAIN=$D
	D=$U
	at "$WORK/tenants.json" root
	D=$DMAIN
	stop
	SBIN=""
	E0=$("$BIN" log read --dir "$U" | grep -c '"entry":')
	n0=$(wc -l <"$U.err")
	rm -f "$U/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$U" --tokens "$TOK" --secret-key "$U.secrets.key" --time-scale "$SCALE" >>"$U.out" 2>>"$U.err" &
	PID=$!
	i=0
	while kill -0 "$PID" 2>/dev/null; do
		[ -f "$U/nextgen.addr" ] && fail "this build opened the API on a store a build of this release made without the usage tables"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "this build neither served nor exited within 30 s on a store made without the usage tables"
		sleep 0.1
	done
	wait "$PID"
	C19=$?
	PID=""
	[ "$C19" != 0 ] || fail "this build exited 0 on a store made without the usage tables"
	REF9=$(tail -n +$((n0 + 1)) "$U.err" | grep '(P0521)')
	[ -n "$REF9" ] || fail "the refusal does not name P0521: $(tail -n +$((n0 + 1)) "$U.err")"
	case $REF9 in *"this store was made before usage was counted: its database has no usage tables"*) ;; *) fail "the refusal is not for the missing usage tables: $REF9" ;; esac
	tail -n +$((n0 + 1)) "$U.err" | grep -E '\((P0506|P0507|P0512|P0522)' && fail "another refusal came with P0521"
	E1=$("$BIN" log read --dir "$U" | grep -c '"entry":')
	[ "$E1" = "$E0" ] || fail "the refused start changed the store's entries from $E0 to $E1"
	SBIN=$UB start "$U"
	D=$U
	nx 0 get tenant loop --tenant root --field id
	D=$DMAIN
	stop
	SBIN=""
	PID=$MAINPID
	MAINPID=""
	say "9. a store a build of this release made with no usage or budget tables (an overlay of this tree; its seed is the pin), cleanly stopped, is refused by this build at start, exit $C19, before serving, its $E0 store entries unchanged; that build opens it again:"
	say "   ${REF9#nextgen server: }"
	rm -rf "$OVU" "$U" "$U.secrets.key" "$U.out" "$U.err" "$UB"
	say "PASS 1.9"
	nested_reads
	say "PASS 1"
fi

if wants 2; then
	step "2. A write budget on people's and agents' writes, refused at admission"
	[ -n "$FPID" ] || fake
	nx 0 get tenant loop --tenant root --field id
	LOOP=$OUT
	# budget TENANT FIELD: from a usage reply in $OUT made with --json, a figure
	# of the tenant's write budget: rate, capacity, level, above_in_ms, running.
	budget() {
		say "$OUT" | awk -v t="$1" -v f="\"$2\":" '
			/^      "tenant": / { cur = $2; gsub(/[",]/, "", cur) }
			cur == t && $1 == f { v = $2; gsub(/,/, "", v); print v; exit }'
	}
	# setbudget TENANT VALUE: a root administrator's changeset in root that sets
	# the tenant's write_budget and nothing else; its output in $OUT.
	setbudget() {
		printf '{"changes": [{"op": "put", "kind": "tenant", "name": "%s", "fields": {"description": "made by scripts/write-budgets.sh", "write_budget": %s}}]}\n' "$1" "$2" >"$WORK/budget.json"
		nx any apply -f "$WORK/budget.json" --tenant root
	}
	# The churn's workloads, put before any budget.
	# shellcheck disable=SC2086
	wl b-0 b-1 b-2 b-3 b-4 b-5 >"$WORK/b.json"
	at "$WORK/b.json" loop
	# loop's child, made before any budget.
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "sub", "fields": {"description": "made by scripts/write-budgets.sh"}}]}\n' >"$WORK/sub0.json"
	at "$WORK/sub0.json" loop

	setbudget loop 61440
	need committed "setting loop's write_budget"
	nx 0 usage --tenant loop
	say "$OUT"
	need "  write budget (changes): 61440 bytes a minute, 614400 at most; level now 614400 bytes" "usage --tenant loop"
	say "1. a root administrator set loop's write_budget to 61440 bytes a minute with a changeset in root; usage shows the level full, at 614400 bytes (C = 10 R)"
	say "PASS 2.1"

	nx 0 status --field last
	I0=$OUT
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" probe --tenant quiet --duration 90s --prefix p --dir "$D" >"$WORK/probe.out" 2>&1 &
	PPID2=$!
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" load --tenant loop --churn 6 --every 0.5s --duration 90s --prefix b --dir "$D" >"$WORK/churn2.out" 2>&1 || fail "load --churn: $(tail -5 "$WORK/churn2.out")"
	wait "$PPID2" || fail "probe: $(tail -5 "$WORK/probe.out")"
	nx 0 status --field last
	I1=$OUT
	cat "$WORK/churn2.out"
	cat "$WORK/probe.out"
	REFUSED=$(sed -n 's/^churn refusals .*Q0102: \([0-9]*\).*/\1/p' "$WORK/churn2.out")
	[ -n "$REFUSED" ] && [ "$REFUSED" -gt 0 ] || fail "load --churn in loop met no Q0102: $(cat "$WORK/churn2.out")"
	grep -q '^other errors 0$' "$WORK/churn2.out" || fail "load --churn met errors other than refusals: $(cat "$WORK/churn2.out")"
	# The first refusal, and when Q0101 came too, the first of each code.
	FIRST=$(sed -n 's/^first refusal Q0102: //p' "$WORK/churn2.out" | head -1)
	[ -n "$FIRST" ] || FIRST=$(sed -n 's/^first refusal: //p' "$WORK/churn2.out" | head -1)
	case $FIRST in *"error[Q0102] tenant root/loop has spent its write budget: its level is "*" bytes, refilling at 61440 bytes a minute"*"retry after "*" ms"*) ;; *) fail "the first refusal does not name loop, its level, its rate and a retry time: $FIRST" ;; esac
	grep -q '^apply refusals: none$' "$WORK/probe.out" || fail "quiet's probe was refused: $(cat "$WORK/probe.out")"
	grep -q '^apply: count [0-9]*, .*errors 0$' "$WORK/probe.out" || fail "quiet's probe met errors: $(cat "$WORK/probe.out")"
	DELS2=$(sed -n 's/^deletes \([0-9]*\), puts \([0-9]*\),.*/\1/p' "$WORK/churn2.out")
	PUTS2=$(sed -n 's/^deletes \([0-9]*\), puts \([0-9]*\),.*/\2/p' "$WORK/churn2.out")
	say "2. load --churn 6 --every 0.5s --duration 90s in loop met Q0102 $REFUSED times; quiet's probe over the same 90 s had no refusal and no error. The first refusal:"
	say "   $FIRST"
	say "PASS 2.2"

	# The bound, read from the log while only the churn has been charged to
	# loop's level.
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets1.out" 2>&1 || fail "debug budgets after the churn: $(cat "$WORK/budgets1.out")"

	# loop at a rate of 600 bytes a minute (C = 6000 bytes): a few puts spend it,
	# and the debt lasts minutes, so the steps below run while loop is refused.
	setbudget loop 600
	need committed "lowering loop's write_budget"
	i=0
	while :; do
		wl "l$i" >"$WORK/l.json"
		nx any apply -f "$WORK/l.json" --tenant loop
		has "error[Q0102]" && break
		need committed "a put in loop"
		i=$((i + 1))
		[ $i -gt 20 ] && fail "loop at 600 bytes a minute is still not refused after 20 puts"
	done
	REFUSED3=$OUT
	nx 0 delete workload b-0 --tenant loop
	need committed "delete workload b-0 in loop"
	DELOUT=$OUT
	wl l9 >"$WORK/l9.json"
	nx any apply -f "$WORK/l9.json" --tenant loop
	need "error[Q0102] tenant root/loop" "a put in loop after the delete"
	# A changeset of a shape that skips the check before the queue is refused in
	# its turn, and the refusal names the charge.
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "sub", "fields": {"description": "changed by scripts/write-budgets.sh"}}]}\n' >"$WORK/sub.json"
	nx any apply -f "$WORK/sub.json" --tenant loop
	need "this changeset would be charged about " "a child tenant put in loop"
	INTURN=$OUT
	say "3. at 600 bytes a minute, loop's put of l$i is refused:"
	say "   $REFUSED3"
	say "   delete workload b-0 --tenant loop is admitted: $DELOUT"
	say "   the next put is refused again; a refusal in the turn names the charge:"
	say "   $INTURN"
	say "PASS 2.3"

	cat "$WORK/budgets1.out"
	grep -q '^budgets ok: no violation$' "$WORK/budgets1.out" || fail "debug budgets after the churn: $(cat "$WORK/budgets1.out")"
	BURST=$(grep -A4 "^tenant loop (" "$WORK/budgets1.out" | grep 'the largest burst')
	[ -n "$BURST" ] || fail "debug budgets names no burst for loop: $(cat "$WORK/budgets1.out")"
	CH=$(grep -A2 "^tenant loop (" "$WORK/budgets1.out" | sed -n 's/^  charged to its level: \([0-9]*\) refusable entries, \([0-9]*\) bytes, from running \([0-9]*\) to \([0-9]*\) ms;.*/\2 \3 \4/p')
	[ -n "$CH" ] || fail "debug budgets prints no charges for loop: $(cat "$WORK/budgets1.out")"
	# shellcheck disable=SC2086
	set -- $CH
	RB=$1
	SPAN=$(($3 - $2))
	MAXE=$(say "$BURST" | sed -n 's/.*the largest refusable entry \([0-9]*\):.*/\1/p')
	LIMIT=$((614400 + 61440 * SPAN / 60000 + MAXE))
	[ "$RB" -le "$LIMIT" ] || fail "loop's refusable charges, $RB bytes over $SPAN ms, pass 614400 + 61440 a minute + one entry ($MAXE) = $LIMIT"
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets2.out" 2>&1 || fail "debug budgets after step 3: $(cat "$WORK/budgets2.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets2.out" || fail "debug budgets after step 3: $(cat "$WORK/budgets2.out")"
	say "4. debug budgets, after the churn and again after step 3, finds no refusable entry committed at or below zero and the store's levels equal to the rule's. The refusable writes charged to loop at 61440 bytes a minute: $RB bytes over $SPAN ms of running time, against 614400 + 61440 x $SPAN / 60000 + one entry of $MAXE = $LIMIT bytes"
	say "PASS 2.4"

	# kill -9 with loop below zero, 30 s down, start: the level is as it was,
	# refilled only by the running time the server ran.
	stopfake
	nx 0 usage --tenant loop --json
	L0=$(budget root/loop level)
	R0=$(budget root/loop running)
	integer "$L0" "loop's level"
	number "$R0" "loop's running time"
	[ "$L0" -lt 0 ] || fail "loop's level is not below zero before the kill: $L0"
	kill -9 "$PID"
	wait "$PID" 2>/dev/null
	PID=""
	sleep 30
	# shellcheck disable=SC2086
	start "$D" $LOGFLAGS
	nx 0 usage --tenant loop --json
	L1=$(budget root/loop level)
	R1=$(budget root/loop running)
	RATE=$(budget root/loop rate)
	integer "$L1" "loop's level after the start"
	number "$R1" "loop's running time after the start"
	number "$RATE" "loop's rate"
	# The running clock starts again from the last entry's running time, so a
	# read after the start may be a little behind one before the kill.
	DT=$((R1 - R0))
	[ "$DT" -gt -15000 ] && [ "$DT" -lt 15000 ] || fail "the running time moved by $DT ms across a kill and 30 s down"
	WANT=$((L0 + RATE * DT / 60000))
	[ $((L1 - WANT)) -le 1 ] && [ $((WANT - L1)) -le 1 ] || fail "loop's level after the start is $L1 bytes; before the kill $L0, refilled at $RATE a minute for the $DT ms of running time between the reads, $WANT"
	[ "$L1" -lt 0 ] || fail "loop's level after the start is not below zero: $L1"
	wl l8 >"$WORK/l8.json"
	nx any apply -f "$WORK/l8.json" --tenant loop
	need "error[Q0102] tenant root/loop" "the first put in loop after the start"
	AFTER=$OUT
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets3.out" 2>&1 || fail "debug budgets after the start: $(cat "$WORK/budgets3.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets3.out" || fail "debug budgets after the start: $(cat "$WORK/budgets3.out")"
	ROW=$(grep "^tenant loop (" "$WORK/budgets3.out" | sed -n 's/.*; level \(-*[0-9]*\) bytes at running \([0-9]*\) ms, as the store holds it$/\1 \2/p')
	[ -n "$ROW" ] || fail "debug budgets prints no level for loop: $(cat "$WORK/budgets3.out")"
	nx 0 usage --tenant loop --json
	L2=$(budget root/loop level)
	R2=$(budget root/loop running)
	integer "$L2" "loop's level"
	# shellcheck disable=SC2086
	set -- $ROW
	WANT2=$(($1 + RATE * (R2 - $2) / 60000))
	[ $((L2 - WANT2)) -le 1 ] && [ $((WANT2 - L2)) -le 1 ] || fail "debug budgets' row for loop ($1 bytes at running $2) refilled to usage's running $R2 is $WANT2; usage prints $L2"
	DBROW="$1 bytes at running $2 ms"
	# The first entry stamped after the start, a delete, which a spent budget
	# never refuses: its running time follows usage's read before it, not the
	# 30 s down, and the level after it is the rule's: the level read before,
	# refilled to the entry's running time, charged down to no lower than -C,
	# then refilled to the next read.
	DW=""
	for n in b-1 b-2 b-3 b-4 b-5; do
		nx any get workload "$n" --tenant loop --field id
		[ "$CODE" = 0 ] && DW=$n && break
	done
	[ -n "$DW" ] || fail "loop holds none of the churn's workloads b-1 to b-5"
	nx 0 status --field last
	X5=$OUT
	number "$X5" "the last index"
	nx 0 delete workload "$DW" --tenant loop
	need committed "delete workload $DW in loop after the start"
	"$BIN" log read --dir "$D" --from $((X5 + 1)) >"$WORK/l25.json" 2>&1 || fail "log read: $(cat "$WORK/l25.json")"
	EL=$(grep '"cs":{"id":"[^"]*","t":"'"$LOOP"'"' "$WORK/l25.json")
	[ "$(say "$EL" | grep -c .)" = 1 ] || fail "after index $X5 the log holds other than one changeset of loop's: $(cat "$WORK/l25.json")"
	RE=$(say "$EL" | sed -n 's/.*"running":\([0-9]*\),.*/\1/p')
	EB=$(say "$EL" | sed -n 's/.*"bytes":\([0-9]*\),.*/\1/p')
	number "$RE" "the delete's running time"
	number "$EB" "the delete's bytes"
	nx 0 usage --tenant loop --json
	L3=$(budget root/loop level)
	R3=$(budget root/loop running)
	integer "$L3" "loop's level after the delete"
	number "$R3" "loop's running time after the delete"
	[ $((RE - R2)) -ge 0 ] && [ $((RE - R2)) -lt 15000 ] || fail "the first entry after the start is stamped at running $RE ms, $((RE - R2)) ms after usage's read at $R2 ms"
	LB=$((L2 + RATE * (RE - R2) / 60000))
	LA=$((LB - EB - 1024))
	FLOOR=$((-10 * RATE))
	[ "$LB" -lt "$FLOOR" ] && FLOOR=$LB
	[ "$LA" -lt "$FLOOR" ] && LA=$FLOOR
	WANT3=$((LA + RATE * (R3 - RE) / 60000))
	[ $((L3 - WANT3)) -le 2 ] && [ $((WANT3 - L3)) -le 2 ] || fail "loop's level after the first entry since the start, $DW's delete of $((EB + 1024)) bytes at running $RE ms, is $L3 at running $R3; from $L2 at running $R2 by the rule, $WANT3"
	say "5. loop at $L0 bytes at running $R0 ms; kill -9, 30 s down, start: $L1 bytes at running $R1 ms, the level moved by the $DT ms of running time between the reads (the clock starts again from the last entry's), not by the 30 s the server was down; the next put is refused:"
	say "   $AFTER"
	say "   debug budgets reads loop's row as $DBROW, which refilled to $R2 ms is usage's $L2 bytes"
	say "   the first entry after the start, delete workload $DW ($((EB + 1024)) bytes charged), is stamped at running $RE ms, $((RE - R2)) ms after that read; loop's level after it is $L3 bytes at running $R3 ms, the rule's $WANT3"
	nx 0 usage --tenant loop
	need "spent: above zero in"
	say "   usage --tenant loop, in debt:"
	say "$OUT" | sed -n '/^tenant root\/loop /,/^tenant /p' | grep -v '^tenant root/loop/' | sed 's/^/   /'
	say "PASS 2.5"

	# loop below zero changes its child's budget: admitted. A change to the
	# child's description is refused. Then a root administrator sets loop's
	# write_budget to 0, and loop's next apply is admitted. The root tenant's
	# own object is the release's, so no person sets a budget on the root: the
	# parent in debt here is loop.
	nx 0 usage --tenant loop --json
	LV=$(budget root/loop level)
	integer "$LV" "loop's level"
	[ "$LV" -lt 0 ] || fail "loop is no longer below zero for step 6: $LV"
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "sub", "fields": {"description": "made by scripts/write-budgets.sh", "write_budget": 600}}]}\n' >"$WORK/subb.json"
	nx 0 apply -f "$WORK/subb.json" --tenant loop
	need committed "loop's change of its child's budget, with loop at $LV bytes"
	CHILD=$OUT
	nx any apply -f "$WORK/sub.json" --tenant loop
	need "error[Q0102] tenant root/loop" "a change to the child's description in loop"
	setbudget loop 0
	need committed "setting loop's write_budget to 0 while loop is below zero"
	ZERO=$OUT
	wl l7 >"$WORK/l7.json"
	nx 0 apply -f "$WORK/l7.json" --tenant loop
	need committed "loop's next apply, with no budget"
	nx 0 usage --tenant loop
	say "$OUT"
	need "tenant root/loop/sub (live)" "usage --tenant loop"
	need "  write budget (changes): 600 bytes a minute, 6000 at most; level now " "usage --tenant loop"
	# sub's own rate was all of loop's, so it took all of loop's debt when it gained its
	# budget (the debt follows the rate), less nothing: loop's level after the change's own
	# charge, at most about 2,200 bytes below LV. It has refilled at 600 bytes a minute since,
	# and is still below zero. It did not start full, nor at 0.
	nx 0 usage --tenant loop --json
	SL=$(budget root/loop/sub level)
	integer "$SL" "sub's level"
	[ "$SL" -lt 0 ] && [ "$SL" -ge $((LV - 2200)) ] || fail "sub's level is $SL bytes; with all of loop's own rate it takes all of loop's debt, $LV bytes less the change's charge"
	# loop, with no budget now, removes sub's budget, so that 2.7 and 2.10 give loop all of
	# its 600 bytes a minute, as before the tree.
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "sub", "fields": {"description": "made by scripts/write-budgets.sh", "write_budget": 0}}]}\n' >"$WORK/subz.json"
	nx 0 apply -f "$WORK/subz.json" --tenant loop
	need committed "loop's removal of its child's budget"
	nx 0 usage --tenant loop
	has "tenant root/loop (live)
  write budget" && fail "loop still has a budget: $OUT"
	say "6. with loop at $LV bytes, loop's change of its child sub's write_budget alone is admitted: $CHILD"
	say "   a change to sub's description in loop is refused; setting loop's write_budget to 0 is admitted: $ZERO"
	say "   loop's next apply is admitted; sub, given all of loop's own rate, took all of its debt: its level is $SL bytes; loop removed sub's budget"
	say "PASS 2.6"

	# The last index across the refusals: in step 2, only the admitted
	# changesets of loop's, as load counted them; 100 refusals move nothing.
	"$BIN" log read --dir "$D" --from $((I0 + 1)) --to "$I1" >"$WORK/churn.log" 2>"$WORK/log.err" || fail "log read: $(tail -3 "$WORK/log.err")"
	LC=$(grep -c "\"cs\":{\"id\":\"[0-9a-f-]*\",\"t\":\"$LOOP\"" "$WORK/churn.log")
	[ "$LC" = $((DELS2 + PUTS2)) ] || fail "the log holds $LC changesets of loop's between $I0 and $I1; load admitted $DELS2 deletes and $PUTS2 puts"
	setbudget loop 600
	need committed "loop at 600 bytes a minute again"
	i=0
	while :; do
		wl "m$i" >"$WORK/m.json"
		nx any apply -f "$WORK/m.json" --tenant loop
		has "error[Q0102]" && break
		i=$((i + 1))
		[ $i -gt 20 ] && fail "loop is not refused after 20 puts"
	done
	n=0
	prev=""
	while :; do
		nx 0 status --field last
		[ "$OUT" = "$prev" ] && break
		prev=$OUT
		n=$((n + 1))
		[ $n -gt 40 ] && fail "the log still grows 2 min after the fake stopped"
		sleep 3
	done
	LA=$prev
	k=0
	while [ $k -lt 100 ]; do
		nx any apply -f "$WORK/m.json" --tenant loop
		need "error[Q0102] tenant root/loop" "refusal $k of 100"
		k=$((k + 1))
	done
	nx 0 status --field last
	LB=$OUT
	[ "$LB" = "$LA" ] || fail "the last index moved from $LA to $LB across 100 refusals"
	setbudget loop 0
	need committed "loop's budget to 0"
	say "7. between indexes $I0 and $I1, across the churn's $REFUSED refusals, the log holds $LC changesets of loop's: load's $DELS2 deletes and $PUTS2 puts, each admitted; then 100 refused applies in loop leave the last index at $LA"
	say "PASS 2.7"

	# Release 4 (commit 8a4ac8f) refuses this build's store at start.
	R4=${NEXTGEN_WB_R4:-}
	if [ -z "$R4" ]; then
		TOP=$(cd "$ROOT" && git rev-parse --show-toplevel 2>/dev/null) || fail "not in a git checkout; give NEXTGEN_WB_R4"
		mkdir -p "$WORK/r4src"
		(cd "$TOP" && git archive "$R4_REF" experiments/first-build) | tar -x -C "$WORK/r4src" || fail "git archive $R4_REF"
		(cd "$WORK/r4src/experiments/first-build" && nice -n 19 go build -p 4 -o "$WORK/nextgen-r4" ./cmd/nextgen) || fail "go build at $R4_REF"
		rm -rf "$WORK/r4src"
		R4=$WORK/nextgen-r4
	fi
	N5=$WORK/r5
	MAINPID=$PID
	start "$N5"
	DMAIN=$D
	D=$N5
	at "$WORK/tenants.json" root
	setbudget loop 61440
	need committed "a budget on the release 5 store"
	D=$DMAIN
	stop
	E0=$("$BIN" log read --dir "$N5" | grep -c '"entry":')
	T0=$("$BIN" log read --dir "$N5" | wc -l | tr -d ' ')
	X0=$("$BIN" log read --dir "$N5" | tail -1 | sed -n 's/.*"index":\([0-9]*\),.*/\1/p')
	number "$X0" "the release 5 store's last log index"
	n0=$(wc -l <"$N5.err")
	rm -f "$N5/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$R4" server --dir "$N5" --tokens "$TOK" --secret-key "$N5.secrets.key" --time-scale "$SCALE" >>"$N5.out" 2>>"$N5.err" &
	PID=$!
	i=0
	while kill -0 "$PID" 2>/dev/null; do
		[ -f "$N5/nextgen.addr" ] && fail "release 4 opened the API on a release 5 store"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "release 4 neither served nor exited within 30 s on a release 5 store"
		sleep 0.1
	done
	wait "$PID"
	C9=$?
	PID=""
	[ "$C9" != 0 ] || fail "release 4 exited 0 on a release 5 store"
	REF4=$(tail -n +$((n0 + 1)) "$N5.err" | grep '(P0506)')
	[ -n "$REF4" ] || fail "release 4's refusal does not name P0506: $(tail -n +$((n0 + 1)) "$N5.err")"
	E1=$("$BIN" log read --dir "$N5" | grep -c '"entry":')
	T1=$("$BIN" log read --dir "$N5" | wc -l | tr -d ' ')
	[ "$E1" = "$E0" ] || fail "release 4's refused start changed the store's entries from $E0 to $E1"
	"$BIN" log read --dir "$N5" --from $((X0 + 1)) >"$WORK/r4.log" 2>&1 || fail "log read: $(cat "$WORK/r4.log")"
	grep -q '"bytes":' "$WORK/r4.log" && fail "release 4 wrote entries with a payload to a release 5 store: $(cat "$WORK/r4.log")"
	[ "$(wc -l <"$WORK/r4.log" | tr -d ' ')" = $((T1 - T0)) ] || fail "the log's records after index $X0 are not the $((T1 - T0)) added"
	"$BIN" debug budgets --dir "$N5" >"$WORK/budgets4.out" 2>&1 || fail "debug budgets on the release 5 store: $(cat "$WORK/budgets4.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets4.out" || fail "debug budgets on the release 5 store: $(cat "$WORK/budgets4.out")"
	# The killed-store form: this build, with loop in debt, killed with kill -9.
	# Release 4 started once rebuilds the database with its own applier, then
	# refuses. This build does not trust a database whose last entry another
	# release's applier applied: it rebuilds it from the log, and serves the
	# same usage and level rows.
	start "$N5"
	D=$N5
	setbudget loop 600
	need committed "loop's budget to 600 on the release 5 store"
	i=0
	while :; do
		wl "k$i" >"$WORK/k.json"
		nx any apply -f "$WORK/k.json" --tenant loop
		has "error[Q0102]" && break
		need committed "a put in loop on the release 5 store"
		i=$((i + 1))
		[ $i -gt 20 ] && fail "loop at 600 bytes a minute on the release 5 store is still not refused after 20 puts"
	done
	nx 0 usage --tenant root
	U0=$(body | sed 's/; level now .*//' | grep -v 'above zero in')
	kill -9 "$PID"
	wait "$PID" 2>/dev/null
	PID=""
	"$BIN" debug budgets --dir "$N5" >"$WORK/budgets5.out" 2>&1 || fail "debug budgets on the killed release 5 store: $(cat "$WORK/budgets5.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets5.out" || fail "debug budgets on the killed release 5 store: $(cat "$WORK/budgets5.out")"
	LROW=$(grep "^tenant loop (" "$WORK/budgets5.out" | sed -n 's/.*; level \(-[0-9]*\) bytes at running \([0-9]*\) ms, as the store holds it$/\1 bytes at running \2 ms/p')
	[ -n "$LROW" ] || fail "loop is not in debt on the killed release 5 store: $(cat "$WORK/budgets5.out")"
	n0=$(wc -l <"$N5.err")
	rm -f "$N5/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$R4" server --dir "$N5" --tokens "$TOK" --secret-key "$N5.secrets.key" --time-scale "$SCALE" >>"$N5.out" 2>>"$N5.err" &
	PID=$!
	i=0
	while kill -0 "$PID" 2>/dev/null; do
		[ -f "$N5/nextgen.addr" ] && fail "release 4 opened the API on a killed release 5 store"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "release 4 neither served nor exited within 30 s on a killed release 5 store"
		sleep 0.1
	done
	wait "$PID"
	C10=$?
	PID=""
	[ "$C10" != 0 ] || fail "release 4 exited 0 on a killed release 5 store"
	REF5=$(tail -n +$((n0 + 1)) "$N5.err" | grep '(P0506)')
	[ -n "$REF5" ] || fail "release 4's refusal of the killed store does not name P0506: $(tail -n +$((n0 + 1)) "$N5.err")"
	n0=$(wc -l <"$N5.err")
	start "$N5"
	WHY=$(tail -n +$((n0 + 1)) "$N5.err" | grep 'rebuilding .*stamp' | head -1)
	[ -n "$WHY" ] || fail "this build did not say why it rebuilt the database after release 4: $(tail -n +$((n0 + 1)) "$N5.err")"
	nx 0 usage --tenant root
	U1=$(body | sed 's/; level now .*//' | grep -v 'above zero in')
	[ "$U1" = "$U0" ] || fail "usage --tenant root before the kill: $U0; after release 4's start and this build's: $U1"
	"$BIN" debug budgets --dir "$N5" >"$WORK/budgets6.out" 2>&1 || fail "debug budgets after release 4's start: $(cat "$WORK/budgets6.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets6.out" || fail "debug budgets after release 4's start: $(cat "$WORK/budgets6.out")"
	grep '^tenant \|as the store holds it' "$WORK/budgets5.out" >"$WORK/rows5"
	grep '^tenant \|as the store holds it' "$WORK/budgets6.out" >"$WORK/rows6"
	cmp -s "$WORK/rows5" "$WORK/rows6" || fail "the level rows before release 4's start and after: $(diff "$WORK/rows5" "$WORK/rows6")"
	stop
	D=$DMAIN
	PID=$MAINPID
	MAINPID=""
	say "8. release 4 ($R4_REF) refuses a release 5 store at start, exit $C9, before serving; its $E0 store entries are unchanged; the $((T1 - T0)) log records after index $X0 that its election added carry no payload; debug budgets on the store prints budgets ok; the refusal:"
	say "   $REF4"
	say "   the same store, loop in debt at $LROW, killed with kill -9: release 4 started once exits $C10 with P0506; this build then rebuilds the database and serves it:"
	say "   $WHY"
	say "   usage --tenant root (without the level now) and debug budgets' rows equal what they were before release 4's start; debug budgets prints budgets ok"
	say "PASS 2.8"

	# Refusals both before the turn and in it, counted since the start in 2.5.
	nx 0 status --field admit_budget_refused_before
	RB9=$OUT
	nx 0 status --field admit_budget_refused_in_turn
	RT9=$OUT
	number "$RB9" "admit_budget_refused_before"
	number "$RT9" "admit_budget_refused_in_turn"
	[ "$RB9" -gt 0 ] || fail "no refusal was made before its turn since the start in 2.5"
	[ "$RT9" -gt 0 ] || fail "no refusal was made in its turn since the start in 2.5"
	case $AFTER in *"; refused before its turn; nothing was written;"*) ;; *) fail "2.5's refusal was not made before its turn: $AFTER" ;; esac
	case $INTURN in *"; this changeset would be charged about "*) ;; *) fail "2.3's refusal was not made in its turn: $INTURN" ;; esac
	say "9. since the start in 2.5, status counts $RB9 refusals before the turn (admit_budget_refused_before) and $RT9 in it (admit_budget_refused_in_turn); 2.5's refusal says \"refused before its turn\", 2.3's names the charge"
	say "PASS 2.9"

	# A committed request's replay while its tenant is in debt answers its
	# stored reply; a new request is refused.
	setbudget loop 600
	need committed "loop's budget to 600 again"
	"$BIN" id >"$WORK/rid" || fail "nextgen id"
	RID=$(cat "$WORK/rid")
	wl r0 >"$WORK/r0.json"
	nx 0 apply -f "$WORK/r0.json" --tenant loop --request-id "$RID"
	need committed "a put in loop with a request ID"
	i=1
	while :; do
		wl "r$i" >"$WORK/r.json"
		nx any apply -f "$WORK/r.json" --tenant loop
		has "error[Q0102]" && break
		need committed "a put in loop"
		i=$((i + 1))
		[ $i -gt 20 ] && fail "loop at 600 bytes a minute is still not refused after 20 puts"
	done
	nx 0 apply -f "$WORK/r0.json" --tenant loop --request-id "$RID"
	need "replayed: the stored reply of index " "the replay of a committed put in debt"
	REPLAY=$(say "$OUT" | grep '^replayed: ')
	"$BIN" id >"$WORK/rid2" || fail "nextgen id"
	nx any apply -f "$WORK/r0.json" --tenant loop --request-id "$(cat "$WORK/rid2")"
	need "error[Q0102] tenant root/loop" "the same put with a new request ID in debt"
	NEWREQ=$OUT
	setbudget loop 0
	need committed "loop's budget to 0 again"
	say "10. with loop in debt, the replay of its committed put r0 with the same request ID answers $REPLAY; the same put with a new request ID is refused:"
	say "   $NEWREQ"
	say "PASS 2.10"

	# A debt far below -C is not forgiven by time: debug conformance commits one
	# entry of more than 21 C at a full level in its own store, reads the level
	# again 20 minutes and 1 s of running time later, and stamps a delete there.
	NEXTGEN_READ_CHECK=$WORK/conformance2.nested "$BIN" debug conformance --dir "$WORK/conformance2" >"$WORK/conformance2.out" 2>"$WORK/conformance2.err" || fail "debug conformance: $(tail -5 "$WORK/conformance2.out") $(tail -5 "$WORK/conformance2.err")"
	grep -qx "ok usage" "$WORK/conformance2.out" || fail "debug conformance does not print ok usage: $(cat "$WORK/conformance2.out")"
	"$BIN" debug budgets --dir "$WORK/conformance2.debt" >"$WORK/budgets7.out" 2>&1 || fail "debug budgets on the conformance check's debt store: $(cat "$WORK/budgets7.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets7.out" || fail "debug budgets on the conformance check's debt store: $(cat "$WORK/budgets7.out")"
	DROW=$(grep "^tenant debt-" "$WORK/budgets7.out" | sed -n 's/.*: rate \([0-9]*\) bytes a minute; level \(-[0-9]*\) bytes at running \([0-9]*\) ms, as the store holds it$/\1 \2 \3/p')
	[ -n "$DROW" ] || fail "the debt store's tenant is not in debt: $(cat "$WORK/budgets7.out")"
	# shellcheck disable=SC2086
	set -- $DROW
	[ "$3" -ge 1200000 ] || fail "the debt store's level was last stamped at running $3 ms, before 20 minutes"
	say "11. debug conformance prints ok usage; in its debt store, a tenant at $1 bytes a minute (C = $((10 * $1)) bytes) is still at $2 bytes at running $3 ms, past 20 minutes after its large entry; debug budgets prints budgets ok"
	say "PASS 2.11"
	nested_reads
	say "PASS 2"
fi

if wants 3; then
	step "3. The budget along the tree"
	# Step 3 runs on a store of its own, with no node: every sub-step is about
	# admission and the levels. The main server waits, as in 2.8.
	MAINPID=$PID
	DMAIN=$D
	D=$WORK/tree
	start "$D"
	# putb PARENT NAME VALUE: a changeset in PARENT that sets its child NAME's
	# write_budget and nothing else; its output in $OUT.
	putb() {
		printf '{"changes": [{"op": "put", "kind": "tenant", "name": "%s", "fields": {"description": "made by scripts/write-budgets.sh", "write_budget": %s}}]}\n' "$2" "$3" >"$WORK/putb.json"
		nx any apply -f "$WORK/putb.json" --tenant "$1"
	}
	# kids PARENT NAME...: a changeset in PARENT that makes tenants.
	kids() {
		local p=$1 sep="" n
		shift
		{
			printf '{"changes": ['
			for n in "$@"; do
				printf '%s{"op": "put", "kind": "tenant", "name": "%s", "fields": {"description": "made by scripts/write-budgets.sh"}}' "$sep" "$n"
				sep=", "
			done
			printf ']}\n'
		} >"$WORK/kids.json"
		at "$WORK/kids.json" "$p"
	}
	# many PREFIX N: a changeset of N busybox workloads named PREFIX-0 upward.
	many() {
		local i=0 sep=""
		printf '{"changes": ['
		while [ $i -lt "$2" ]; do
			printf '%s{"op": "put", "kind": "workload", "name": "%s-%d", "fields": {"image": "docker.io/library/busybox:1.37"}}' "$sep" "$1" $i
			sep=", "
			i=$((i + 1))
		done
		printf ']}\n'
	}
	# tbudget TENANT FIELD: from a usage reply in $OUT made with --json, a figure
	# of the tenant's write budget (the same reading as step 2's budget).
	tbudget() {
		say "$OUT" | awk -v t="$1" -v f="\"$2\":" '
			/^      "tenant": / { cur = $2; gsub(/[",]/, "", cur) }
			cur == t && $1 == f { v = $2; gsub(/,/, "", v); print v; exit }'
	}
	# block PATH: the tenant's lines in a usage reply in $OUT.
	block() { say "$OUT" | awk -v t="tenant $1 (" 'index($0, "tenant ") == 1 { in_t = (index($0, t) == 1) } in_t'; }
	kids root team flip wide
	kids team a b c
	kids flip kid

	# team at 120 KiB a minute, team/c at 60 KiB; team/a and team/b have none.
	putb root team 122880
	need committed "team's write budget"
	putb team c 61440
	need committed "team/c's write budget, set in team"
	nx 0 usage --tenant team
	say "$OUT"
	block root/team | grep -q '^  draws on the budget of root/team$' || fail "team does not draw on its own budget: $OUT"
	block root/team/c | grep -q '^  draws on the budget of root/team/c$' || fail "team/c does not draw on its own budget: $OUT"
	block root/team | grep -q '^  write budget (changes): 61440 bytes a minute, 614400 at most' || fail "team's own rate is not 120 KiB less team/c's 60 KiB: $OUT"
	block root/team | grep -q '^    its budget is 122880 bytes a minute; the budgets below it hold 61440 of it$' || fail "usage --tenant team does not say what the budgets below team hold: $OUT"
	# Churn in team/a, in changesets of 100 new workloads, until team's level
	# is spent: each is charged to team.
	i=0
	while :; do
		many "a$i" 100 >"$WORK/a.json"
		nx any apply -f "$WORK/a.json" --tenant team/a
		has "error[Q0102]" && break
		need committed "a put of 100 workloads in team/a"
		i=$((i + 1))
		[ $i -gt 200 ] && fail "team/a is not refused after 200 puts of 100 workloads"
	done
	need "error[Q0102] tenant root/team has spent its write budget" "the refusal in team/a"
	need "a write in root/team/a draws on the budget of root/team" "the refusal in team/a"
	CHURN=$i
	wl b0 >"$WORK/b0.json"
	nx any apply -f "$WORK/b0.json" --tenant team/b
	need "error[Q0102] tenant root/team has spent its write budget" "team/b's apply"
	need "a write in root/team/b draws on the budget of root/team" "team/b's apply"
	REFB=$OUT
	wl c0 >"$WORK/c0.json"
	nx 0 apply -f "$WORK/c0.json" --tenant team/c
	need committed "team/c's apply, with team spent"
	nx 0 usage --tenant team
	block root/team/a | grep -q '^  draws on the budget of root/team$' || fail "team/a does not draw on team's budget: $OUT"
	DRAWS=$(block root/team/a | head -2 | tr '\n' ' ')
	nx 0 usage --tenant team --json
	TL=$(tbudget root/team level)
	CL=$(tbudget root/team/c level)
	integer "$TL" "team's level"
	integer "$CL" "team/c's level"
	[ "$TL" -le 0 ] || fail "team's level is $TL after the churn"
	[ "$CL" -gt 0 ] || fail "team/c's level is $CL"
	say "1. team at 122880 bytes a minute, team/c at 61440 (set in team), team/a and team/b with none: $CHURN puts of 100 workloads in team/a spent team's level, to $TL bytes; team/b's apply is refused:"
	say "   $REFB"
	say "   team/c's apply is admitted; team/c's own level is $CL bytes. usage --tenant team: $DRAWS"
	say "PASS 3.1"

	# team/b at 90 KiB does not fit team's 120 KiB with team/c's 60 KiB.
	putb team b 92160
	[ "$CODE" != 0 ] || fail "team/b at 92160 was admitted: $OUT"
	need "error[P0605]" "team/b at 90 KiB"
	need "tenant root/team has a write budget of 122880 bytes (120 KiB) a minute" "team/b at 90 KiB"
	need "would total 153600 bytes (150 KiB)" "team/b at 90 KiB"
	P605=$OUT
	putb team b 61440
	need committed "team/b at 60 KiB, set in team while team is spent"
	nx 0 usage --tenant team --json
	TR=$(tbudget root/team rate)
	TA=$(tbudget root/team above_in_ms)
	TH=$(tbudget root/team held)
	[ "$TR" = 0 ] || fail "team's own rate is $TR with team/b and team/c holding all of its budget"
	[ "$TA" = -1 ] || fail "team's level says it is above zero in $TA ms at a rate of 0"
	[ "$TH" = 122880 ] || fail "the budgets below team hold $TH, want 122880"
	nx 0 usage --tenant team
	need "  write budget (changes): 0 bytes a minute, 0 at most; level now" "usage --tenant team"
	need ", spent: it refills at nothing" "usage --tenant team"
	wl a9 >"$WORK/a9.json"
	nx any apply -f "$WORK/a9.json" --tenant team/a
	need "error[Q0102] tenant root/team" "a put in team/a with team's own rate at 0"
	need "the budgets of the tenants below it hold all of it" "a put in team/a with team's own rate at 0"
	say "2. team/b at 92160 bytes a minute is refused:"
	say "   $P605"
	say "   team/b at 61440 is admitted; team's own rate is then $TR (the budgets below hold $TH), its level never above zero again at that rate ($TA); a put in team/a is refused:"
	say "   $OUT"
	say "PASS 3.2"

	# The subtree's bound, from the log.
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets31.out" 2>&1 || fail "debug budgets: $(cat "$WORK/budgets31.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets31.out" || fail "debug budgets: $(cat "$WORK/budgets31.out")"
	TOPL=$(sed -n '/^tenant team (/,/^tenant /p' "$WORK/budgets31.out" | grep '^  as a top, root/team and every tenant below it: ')
	[ -n "$TOPL" ] || fail "debug budgets prints no subtree line for team: $(cat "$WORK/budgets31.out")"
	# shellcheck disable=SC2046
	set -- $(say "$TOPL" | sed -n 's/.*: \([0-9]*\) refusable entries, \([0-9]*\) bytes; the largest burst over its budget \([0-9]*\) bytes a minute times its span: \(-*[0-9]*\) bytes; the bound, .*: \([0-9]*\) bytes$/\1 \2 \3 \4 \5/p')
	[ $# = 5 ] || fail "debug budgets' subtree line for team does not parse: $TOPL"
	[ "$3" = 122880 ] || fail "team's subtree is checked at $3 bytes a minute"
	[ "$4" -le "$5" ] || fail "team's subtree burst $4 passes its bound $5"
	[ "$2" -gt 614400 ] || fail "team's subtree was charged $2 bytes, less than team's level held after team/c's"
	say "3. debug budgets checks every refusable entry charged in team's subtree, at team's 122880 bytes a minute, over any span:"
	say "   $TOPL"
	say "PASS 3.3"

	# usage in pages over 4,546 tenants: root/wide, 45 children, 100 below each.
	# Slice 2 read a subtree in one read, and a tree of 2,000 to 4,000 tenants
	# passed the read's budget (R0101).
	j=0
	NAMES=""
	while [ $j -lt 45 ]; do
		NAMES="$NAMES w$j"
		j=$((j + 1))
	done
	# shellcheck disable=SC2086
	kids wide $NAMES
	for n in $NAMES; do
		j=0
		K=""
		while [ $j -lt 100 ]; do
			K="$K g$j"
			j=$((j + 1))
		done
		# shellcheck disable=SC2086
		kids "wide/$n" $K
	done
	AFTER=""
	PAGES=0
	VISITED=0
	: >"$WORK/pages.tenants"
	while :; do
		if [ -z "$AFTER" ]; then nx 0 usage --tenant wide --json; else nx 0 usage --tenant wide --json --after "$AFTER"; fi
		PAGES=$((PAGES + 1))
		V=$(say "$OUT" | sed -n 's/^  "visited": \([0-9]*\),*$/\1/p')
		number "$V" "page $PAGES's visited"
		VISITED=$((VISITED + V))
		say "$OUT" | sed -n 's/^      "tenant": "\(.*\)",$/\1/p' >>"$WORK/pages.tenants"
		AFTER=$(say "$OUT" | sed -n 's/^  "next": "\(.*\)"$/\1/p')
		[ -n "$AFTER" ] || break
		[ $PAGES -gt 40 ] && fail "usage of wide is still truncated after 40 pages"
	done
	[ "$VISITED" = 4546 ] || fail "the pages visited $VISITED tenants, want 4546"
	SHOWN=$(sort "$WORK/pages.tenants" | uniq | grep -c .)
	DUP=$(sort "$WORK/pages.tenants" | uniq -d | grep -c .)
	[ "$SHOWN" = 46 ] || fail "the pages show $SHOWN tenants with a charge, want 46 (wide and its 45 children)"
	[ "$DUP" = 0 ] || fail "the pages show $DUP tenants twice"
	nx 0 usage --tenant wide --limit 1000
	need "truncated: this page visited 1000 tenants; the next page: --after " "usage --tenant wide --limit 1000"
	nx any usage --tenant wide --limit 1001
	[ "$CODE" != 0 ] || fail "usage --limit 1001 exited 0: $OUT"
	need "limit \"1001\": a number from 1 to 1000" "usage --limit 1001"
	nx 0 get tenant w0 --tenant wide --field id
	W0=$OUT
	nx any usage --tenant team --after "$W0"
	[ "$CODE" != 0 ] || fail "usage --tenant team --after a tenant of wide exited 0: $OUT"
	need "not a tenant below root/team" "usage --tenant team --after a tenant of wide"
	say "4. usage --tenant wide over 4546 tenants (wide, 45 children, 100 below each) in $PAGES pages of at most 500, each its own read: $VISITED visited, each of the 46 with a charge shown once; --limit 1001 is refused, and so is --after a tenant not below the one asked"
	say "PASS 3.4"

	# The measured attack, now bounded: a parent in debt changes its child's
	# budget 200 times. Each change is charged to flip's allowance, which
	# refills at flip's whole budget and refuses once spent, with Q0104.
	putb root flip 600
	need committed "flip's write budget"
	i=0
	while :; do
		wl "f$i" >"$WORK/f.json"
		nx any apply -f "$WORK/f.json" --tenant flip
		has "error[Q0102]" && break
		i=$((i + 1))
		[ $i -gt 20 ] && fail "flip at 600 bytes a minute is not refused after 20 puts"
	done
	nx 0 status --field last
	X0=$OUT
	L0=$(fig log_live_bytes)
	N=0
	R=0
	k=0
	while [ $k -lt 200 ]; do
		putb flip kid $((300 + k))
		if has committed; then
			N=$((N + 1))
		else
			need "error[Q0104] tenant root/flip has spent its write budget's allowance for deletes and child budgets" "change $k of kid's budget"
			R=$((R + 1))
		fi
		k=$((k + 1))
	done
	ALLOWREF=$OUT
	L1=$(fig log_live_bytes)
	nx 0 status --field last
	X1=$OUT
	[ "$N" -lt 20 ] || fail "$N of 200 changes of kid's budget were admitted with flip in debt"
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets35.out" 2>&1 || fail "debug budgets: $(cat "$WORK/budgets35.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets35.out" || fail "debug budgets: $(cat "$WORK/budgets35.out")"
	FB=$(sed -n '/^tenant flip (/,/^tenant /p' "$WORK/budgets35.out")
	ALW=$(say "$FB" | grep '^  never refused and charged to its allowance: ')
	BUR=$(say "$FB" | grep '^  the largest burst of never-refused charges ')
	[ -n "$ALW" ] && [ -n "$BUR" ] || fail "debug budgets prints no allowance lines for flip: $FB"
	# shellcheck disable=SC2046
	set -- $(say "$BUR" | sed -n 's/.*times its span: \(-*[0-9]*\) bytes; the bound, .*: \([0-9]*\) bytes$/\1 \2/p')
	[ $# = 2 ] && [ "$1" -le "$2" ] || fail "flip's never-refused burst passes its bound: $BUR"
	say "5. flip at 600 bytes a minute, spent; 200 changes of its child kid's budget: $N admitted, $R refused; the live log grew by $((L1 - L0)) bytes, the last index from $X0 to $X1. The last refusal:"
	say "   $ALLOWREF"
	say "   debug budgets, from the log:"
	say "$ALW"
	say "$BUR"
	say "PASS 3.5"

	# kill -9 mid-churn in team/c; after a start the levels are the log's.
	wl c-0 c-1 c-2 c-3 c-4 c-5 >"$WORK/cc.json"
	at "$WORK/cc.json" team/c
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" load --tenant team/c --churn 6 --every 0.2s --duration 30s --prefix c --dir "$D" >"$WORK/churn3.out" 2>&1 &
	LPID=$!
	sleep 6
	kill -9 "$PID"
	wait "$PID" 2>/dev/null
	PID=""
	kill "$LPID" 2>/dev/null
	wait "$LPID" 2>/dev/null
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets36a.out" 2>&1 || fail "debug budgets on the killed store: $(cat "$WORK/budgets36a.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets36a.out" || fail "debug budgets on the killed store: $(cat "$WORK/budgets36a.out")"
	start "$D"
	nx 0 usage --tenant team --json
	UL=$(tbudget root/team/c level)
	UR=$(tbudget root/team/c running)
	integer "$UL" "team/c's level"
	number "$UR" "team/c's running time"
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets36.out" 2>&1 || fail "debug budgets after the start: $(cat "$WORK/budgets36.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets36.out" || fail "debug budgets after the start: $(cat "$WORK/budgets36.out")"
	# shellcheck disable=SC2046
	set -- $(grep "^tenant c (" "$WORK/budgets36.out" | sed -n 's/.*: rate \([0-9]*\) bytes a minute; level \(-*[0-9]*\) bytes at running \([0-9]*\) ms, as the store holds it$/\1 \2 \3/p')
	[ $# = 3 ] || fail "debug budgets prints no level for team/c: $(cat "$WORK/budgets36.out")"
	WANT=$(($2 + $1 * (UR - $3) / 60000))
	[ "$WANT" -gt 614400 ] && WANT=614400
	[ $((UL - WANT)) -le 1 ] && [ $((WANT - UL)) -le 1 ] || fail "team/c's level after the start is $UL at running $UR; the log's row, $2 bytes at running $3 ms, refilled to it is $WANT"
	ROWS=$(grep -E '^tenant (team|b|c) \(' "$WORK/budgets36.out" | sed 's/ (.*)://')
	say "6. load --churn in team/c, kill -9 after 6 s, a start: debug budgets on the killed store and after the start prints budgets ok, the level rows equal to the rule run over the log:"
	say "$ROWS" | sed 's/^/   /'
	say "   usage reads team/c at $UL bytes at running $UR ms: the log's row refilled to that time"
	say "PASS 3.6"

	# A spent tenant gives a child a budget, writes through it and removes it,
	# again and again. The child's level takes its share of the debt with its
	# rate, so it is above zero no sooner than shed's would be, and the puts in
	# it are refused; the subtree stays within shed's bound, from the log.
	kids root shed
	kids shed kid
	putb root shed 61440
	need committed "shed's write budget"
	i=0
	while :; do
		many "s$i" 100 >"$WORK/s.json"
		nx any apply -f "$WORK/s.json" --tenant shed
		has "error[Q0102]" && break
		need committed "a put of 100 workloads in shed"
		i=$((i + 1))
		[ $i -gt 20 ] && fail "shed at 61440 bytes a minute is not spent after 20 puts of 100 workloads"
	done
	nx 0 usage --tenant shed --json
	SHL=$(tbudget root/shed level)
	integer "$SHL" "shed's level"
	[ "$SHL" -le 0 ] || fail "shed is not spent: $SHL"
	N=0
	R=0
	k=0
	while [ $k -lt 8 ]; do
		# Each change of kid's budget is charged to shed's allowance: wait for it
		# when it is spent, as a person would.
		j=0
		until putb shed kid 1 && has committed; do
			need "error[Q0104]" "giving kid a budget, cycle $k"
			j=$((j + 1))
			[ $j -gt 50 ] && fail "giving kid a budget is still refused after 50 tries: $OUT"
			sleep 0.2
		done
		nx 0 usage --tenant shed --json
		KIDL=$(tbudget root/shed/kid level)
		integer "$KIDL" "kid's level"
		many "k$k" 100 >"$WORK/k.json"
		nx any apply -f "$WORK/k.json" --tenant shed/kid
		if has committed; then
			N=$((N + 1))
		else
			need "error[Q0102] tenant root/shed/kid" "a put of 100 workloads in kid, cycle $k"
			R=$((R + 1))
			KIDREF=$OUT
		fi
		j=0
		until putb shed kid 0 && has committed; do
			need "error[Q0104]" "removing kid's budget, cycle $k"
			j=$((j + 1))
			[ $j -gt 50 ] && fail "removing kid's budget is still refused after 50 tries: $OUT"
			sleep 0.2
		done
		k=$((k + 1))
	done
	"$BIN" debug budgets --dir "$D" >"$WORK/budgets37.out" 2>&1 || fail "debug budgets after the cycles: $(cat "$WORK/budgets37.out")"
	grep -q '^budgets ok: no violation$' "$WORK/budgets37.out" || fail "debug budgets after the cycles: $(cat "$WORK/budgets37.out")"
	SHT=$(sed -n '/^tenant shed (/,/^tenant /p' "$WORK/budgets37.out" | grep '^  as a top, root/shed and every tenant below it: ')
	[ -n "$SHT" ] || fail "debug budgets prints no subtree line for shed: $(cat "$WORK/budgets37.out")"
	say "7. shed at 61440 bytes a minute, spent at $SHL bytes; 8 cycles of giving its child kid 1 byte a minute, a put of 100 workloads in kid, and kid's budget removed: $N admitted, $R refused; kid's level after its last gain $KIDL bytes. The last refusal:"
	say "   ${KIDREF:-none}"
	say "   debug budgets, from the log: budgets ok: no violation"
	say "   $SHT"
	say "PASS 3.7"

	stop
	D=$DMAIN
	PID=$MAINPID
	MAINPID=""
	nested_reads
	say "PASS 3"
fi

nested_reads
stopfake
stop
rm -rf "$WORK"
say ""
say "PASS"
