#!/usr/bin/env bash
# Per-tenant write budgets (plans/write-budgets.md), shown end to end on a fresh
# store with a fake node. Step 1 is slice 1: every entry the store applies is
# charged to one tenant, its size in the log plus 1 KiB, and a tenant reads what
# it was charged. Nothing refuses yet. It needs bash 3.2 and no jq or curl,
# works in a fresh temporary directory, prints each step's result, and on any
# failure prints the step and exits 1.
#
#   scripts/write-budgets.sh
#   NEXTGEN=/path/to/nextgen scripts/write-budgets.sh   # a prebuilt binary
#   STEPS="1" scripts/write-budgets.sh                  # only these steps (default: 1)
#   NEXTGEN_WB_BASE=/path/to/older scripts/write-budgets.sh # sub-step 1.8's older binary
#
# Sub-step 1.8 needs a binary from before usage was counted: NEXTGEN_WB_BASE, or
# one built from commit d448e69 with git archive (BASE_REF to choose another).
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
#   - a server of this build refuses a store made before usage was counted, at
#     start, before serving, with "(P0521)" in its error.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/write-budgets.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
BASE=${NEXTGEN_WB_BASE:-}
BASE_REF=${BASE_REF:-d448e69}
# The main store's log: a segment closed at 64 KiB, a log snapshot every 200
# entries, so segments are sealed and snapshots taken within the run.
LOGFLAGS="--log-segment-bytes 65536 --snapshot-every 200"
STEPS=${STEPS:-"1"}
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
	"$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --token "$TOKEN_node" --dir "$WORK/fake" --time-scale "$SCALE" >>"$WORK/fake/log" 2>&1 &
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

	# A store made before usage was counted: refused at start.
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
	REF=$(tail -n +$((n0 + 1)) "$O.err" | grep '(P0521)')
	[ -n "$REF" ] || fail "the refusal does not name P0521: $(tail -n +$((n0 + 1)) "$O.err")"
	E1=$("$BIN" log read --dir "$O" | grep -c '"entry":')
	[ "$E1" = "$E0" ] || fail "the refused start changed the store's entries from $E0 to $E1"
	PID=$MAINPID
	MAINPID=""
	say "8. a store made by the binary before usage was counted ($BASE_REF), cleanly stopped, is refused by this build at start, exit $C8, before serving, its $E0 store entries unchanged:"
	say "   $REF"
	say "PASS 1.8"
	nested_reads
	say "PASS 1"
fi

nested_reads
stopfake
stop
rm -rf "$WORK"
say ""
say "PASS"
