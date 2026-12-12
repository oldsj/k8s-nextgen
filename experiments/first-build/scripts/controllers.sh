#!/usr/bin/env bash
# The controller model's demonstration (plans/controllers.md, "Slices"), one
# step per slice as each is built. It needs bash 3.2 and no jq or curl, works in
# a fresh temporary directory, prints each step's result, and on any failure
# prints the step and exits 1.
#
#   scripts/controllers.sh
#   NEXTGEN=/path/to/nextgen scripts/controllers.sh   # a prebuilt binary
#   STEPS="1" scripts/controllers.sh                  # only these steps (default: 1 2 3 4 5)
#
# Step 1 (slice 1): a retirement that completes for every kind. A retiring
# object keeps its references until the entry that writes its tombstone, so a
# volume is not set aside while a retiring workload may still have it mounted.
# It runs a fake node, on a fresh store, at --time-scale 10, and a second
# server with --progress-deadline 6s for its sub-step 8.
#
# The fake node is stopped with SIGSTOP while a workload is deleted: a stopped
# process reports nothing, so the workload's instance stays placed and the
# workload stays retiring. A stopped process also receives nothing, so what the
# node was told of a volume is read from its log once it continues: the volume
# is made (no instance has it), then set aside, and never set aside while its
# instance ran.
#
# Step 2 (slice 2): the runtime. Controllers run on declared reads, reports
# and due times, on a fresh store with a fake node. Its sub-steps are numbered
# as plans/controllers.md numbers them, and run in the order 1, 2, 6, 3, 4, 5, 8,
# 9, 7, 8, 9: the first server has no fault and ends with a clean audit scan; the
# second runs on the same store with the test faults of
# NEXTGEN_TEST_CONTROLLER_FAULT (internal/controllers/runtime.go). Sub-step 3
# sleeps 30 s. Sub-step 10, stage 2 with no ticker, is scripts/stage2.sh itself.
#
# Step 2 also relies on:
#   - `controllers` prints, per controller, "N controller:NAME: runs HOW,
#     declaration revision R, ..." and indented "acts on:", "reads:", "observes:",
#     "writes:" and "waits:" lines; `controllers --order` the names alone.
#   - `waits` prints "controller:NAME OBJECT ID: due at T ms on the running
#     clock, in N ms (KIND.FIELD, FORM): REASON".
#   - `audit` prints "controller:NAME: N objects scanned, M decisions", and an
#     indented "error[C0102] ..." line per decision; it exits 1 if it made one.
#   - `decisions --cause` prints "    cause: TRIGGER; read at INDEX; declaration
#     revision R" under each decision.
#   - `status` has controller_invocations, invoked_NAME, invocations_TRIGGER,
#     controller_store_reads, feed_resumes, feed_scans, feed_read_retries,
#     audit_decisions, undeclared_reads and undeclared_writes_refused.
#   - `load --kind note` writes objects of another kind than workload.
#   - the server logs "error[C0101] controller:NAME: the invocation for KIND
#     OBJECT read KIND.FIELD, ..." and the refusal of a decision with its code.
#
# Step 3 (slice 3): why a controller has not acted. `explain --id` gains a
# "controllers" section: each controller that acts on the object's kind, in the
# derived order, with its last decision from the store, its function evaluated
# at the read point and not applied, and what this run's memory holds. It runs
# on a fresh store, with a fake node from its sub-step 5 on. The sub-steps are
# numbered as plans/controllers.md numbers them, with 8 to 11 added, and run in
# the order 1, 8, 4 (first half), 5, 10, 2, 3, 4 (second half), 11, 6, 9. Sub-step
# 7, stage 2's step 7 and stage 4's last step, is those scripts themselves. The
# second half of 4 starts the server with the drop-start test fault, so that
# this run has invoked no controller for the objects it then explains. The
# last server runs with test faults and is not scanned before it stops: its
# feed is stopped on purpose. Step 3 has a time limit of 300 s and its sub-step
# 9 one of 120 s: past either the step's server is killed and the step fails.
#
# Step 3 also relies on:
#   - `explain --id ID` prints, after the lines it printed before, "    controllers,
#     in the order they run for this object. Read point: index I, commit time T;
#     the running clock read N ms.", then one line "      at rest..." or
#     "      not at rest: ...", then "      this run's memory: ..." lines about the
#     whole runtime, then per controller "      controller:NAME" and, indented
#     under it, "from the store: ...", "  cause: ...", "evaluated now, not
#     applied: ..." and "this run's memory: ..." lines.
#   - an evaluated wait reads "waiting until T ms on the running clock, in N ms
#     (the due time of KIND.FIELD, FORM form): REASON..." or "waiting ... No due
#     time: the wait ends with a change to READ, ...".
#   - `status` has feed_stopped, audit_scans_not_run and audit_scan_not_run_last.
#
# Step 4 (slice 4): the damping rule. A controller has a decision budget for
# each object: 20 decisions in hand and one more every 30 s of running time,
# 3 s at this script's time scale. A decision the budget does not cover is
# held: not proposed, and made later from current state. The step runs on a
# fresh store with a fake node, and its first two servers run with the test
# fault instances:loop:loop: an invocation of controller:instances for the
# workload named loop that decided nothing proposes a decision that invokes
# it again. Its sub-steps are numbered as plans/controllers.md numbers them,
# with 6 added (explain does not spend the budget), 7 (a stop is never held)
# and 8 (explain proposes nothing when no budget holds the decision either), and
# run in the order 1, 2, 6, 3, 4, 5, 7, 8. It kills its server three times with
# kill -9, and its last server runs with the test fault
# instances:drop-changes:calm. It needs perl, for millisecond times. Step 4 has
# a time limit of 240 s.
#
# Step 4 also relies on:
#   - `controllers` prints "..., budget B decisions for one object and one more
#     every R ms" on each controller's first line.
#   - `status` has held_NAME for each controller on the runtime, the objects it
#     has a decision held for now, and decision_holds_begun.
#   - `explain --id ID` prints, under a controller, "evaluated now, not applied:
#     held by its decision budget until T ms on the running clock, in N ms (the
#     due time of controller.budget, entry form): ... The decision held: REASON.
#     ..." and "this run's memory: a decision is held by its decision budget,
#     since T ms on the running clock, ...", and the summary "not at rest:
#     controller:NAME has a decision held by its decision budget".
#   - the server logs "warning[C0103] controller:NAME: a decision about OBJECT
#     (ID) is held by its decision budget until T ms on the running clock, ...".
#   - `view workload NAME` prints "  held      held by controller:NAME's decision
#     budget until T ms on the running clock, in N ms: REASON" while a decision
#     about the workload is held.
#   - `controllers` ends the first line of a controller that does not run on the
#     runtime with ", declared and not enforced: it does not run on the runtime".
#
# Step 5 (slice 5, first half): two timed loops on the runtime. The secrets and
# sign-in controllers are functions of one object, invoked by a change or a due
# time, and what they wait for is in the store. The step runs on a fresh store
# with no node, at this script's time scale, with four test settings: both
# outside checks every 4 s (10 min without), the first backoff 4 s (1 min), an
# issuer on loopback, and a file of secret versions whose values a check removes
# from the provider first. Its sub-steps 1 to 3 are the plan's part 1 and 4 to 8
# its part 2; 9 is a restored control plane that is held, and 10 the audit scan.
# It runs the test provider `nextgen debug oidc-provider` on a free loopback port,
# down at first (--down-file), kills its server once with kill -9, and writes
# the marker of a restore by hand into the stopped store for sub-step 9. It
# needs perl, for millisecond times, a free port and the provider's root as JSON.
# Step 5 has a time limit of 240 s.
#
# Step 5 also relies on:
#   - `status` has secret_checks and issuer_reads, how often each outside system
#     was asked by this run, and a figure named held, whose value begins "this
#     control plane was restored", while a restored control plane is held.
#   - `get provider_metadata NAME` prints the fields issuer, attempt_rev,
#     failures, last_error, due_ms and waiting_on, numbered 2 and 14 to 18.
#   - `decisions` prints a failed read's row as "[insert provider_metadata NAME
#     failed attempts N due_ms T, ...]", and `decisions --cause` a due-time cause
#     as "cause: the due time of KIND.FIELD (FORM), T ms on the running clock; ...".
#   - `explain --id ID` prints, for a wait with no due time, "evaluated now, not
#     applied: waiting WHAT. No due time: the wait ends with a change to READ".
#   - `secret show sign-in-key` prints "latest: vN" and one line per version with
#     "controller:sign-in  set".
#   - the server logs "controller:sign-in: this control plane was restored ..."
#     once while held, and "the sign-in key, secret sign-in-key, is at version N
#     of N" at each version it writes.
#   - `nextgen debug oidc-provider --down-file FILE` closes every connection
#     while FILE exists.
#
# What the script relies on from nextgen, beyond scripts/typed-refs.sh's list:
#   - `apply` and `delete` print "  retired KIND NAME ID rev R" for a delete whose
#     own entry retired the object, and "  retire KIND NAME ID rev R" for one that
#     began a retirement; under the objects, one line per referrer a delete waits
#     for: "NAME waits for KIND REFERRER ID (retiring), through FIELD[POS].SUB".
#   - `get --id ID` prints "  held by    ..." lines for a retiring object, and
#     `explain --id ID` "    held by: ..." lines: a referrer as "KIND NAME ID
#     (retiring), through FIELD", a decision as "instance pg/0, placed on node N,
#     which has not reported it stopped".
#   - `explain --changeset C --field outcome` prints "progressing", or
#     "converged at INDEX", or "failed at INDEX: REASON".
#   - `decisions --from I --tenant T` prints one line per decision, in log order,
#     its rows in brackets: "[update instance pg/0 stopped ...]", "[tombstone
#     workload pg retired]", "[update volume_node db node N aside]".
#   - the fake node prints "volume T/NAME attached", "volume T/NAME made: ..." and
#     "volume T/NAME set aside for a later purge" at each change of what it
#     reports of a volume.
#   - `debug conformance` prints "ok retirement".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
X=$ROOT/examples/controllers
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/controllers.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEPS=${STEPS:-"1 2 3 4 5"}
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

# Every server runs with the test hooks. A read begun by a goroutine that holds
# a view fails at the call site and is written here; the script fails on it.
export NEXTGEN_READ_CHECK=$WORK/nested-reads
nested_reads() {
	[ -s "$NEXTGEN_READ_CHECK" ] || return 0
	say "FAIL: a nested read of the store, by call site (the view held, then the read begun):" >&2
	sed -E 's/^.*holds a view opened at (.*) opens another read at ([^;]*);.*$/    \1  then  \2/' "$NEXTGEN_READ_CHECK" | sort -u >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup() {
	if [ -n "$FPID" ]; then
		kill -9 "$FPID" 2>/dev/null
		wait "$FPID" 2>/dev/null
	fi
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start DIR [SERVER FLAGS...]: start a server with the test hooks on, at the
# script's time scale, and wait until it is ready.
start() {
	local dir=$1 i=0
	shift
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" --time-scale "$SCALE" "$@" >>"$dir.out" 2>>"$dir.err" &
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
# fake DIR SERVER-DIR: run the fake node against the server in SERVER-DIR; every
# workload runs. Its output is DIR/log.
fake() {
	mkdir -p "$1"
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$2/nextgen.addr")" --node "$NODE" --dir "$1" --script "page=listen:8080" --time-scale "$SCALE" >>"$1/log" 2>&1 &
	FPID=$!
}
stopfake() {
	kill -CONT "$FPID" 2>/dev/null
	kill -TERM "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
}

# nx WANT ARGS...: run a client command against $D as the owner. Its output is
# in $OUT. Fails unless it exits WANT ("any" takes every exit code).
OUT=""
CODE=0
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT"
	fi
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
# at FILE TENANT: apply FILE as the owner; prints the index it committed at.
at() {
	nx 0 apply -f "$1" --tenant "$2"
	need committed "$1"
	say "$OUT" | sed -n 's/^committed at index //p'
}
last() { nx 0 status --field last; say "$OUT"; }
# changeset: the changeset of the apply or delete whose output is in $OUT.
changeset() { say "$OUT" | sed -n 's/^changeset \([^,]*\),.*/\1/p'; }
# waitfor SECONDS WANT ARGS...: run a client command until its output is WANT.
waitfor() {
	local n=$(($1 * 10)) want=$2
	shift 2
	until nx any "$@" && [ "$OUT" = "$want" ]; do
		n=$((n - 1))
		[ $n -le 0 ] && fail "nextgen $* did not read \"$want\" in time: $OUT"
		sleep 0.1
	done
}
# untilok SECONDS ARGS...: run a client command until it exits 0.
untilok() {
	local n=$(($1 * 10))
	shift
	until nx any "$@" && [ "$CODE" = 0 ]; do
		n=$((n - 1))
		[ $n -le 0 ] && fail "nextgen $* did not succeed in time: $OUT"
		sleep 0.1
	done
}
state() { nx 0 get --id "$1" --field state; say "$OUT"; }
outcome() { nx 0 explain --changeset "$1" --field outcome; say "$OUT"; }
# lineof PATTERN: the number of the first line of $OUT that matches, or fail.
lineof() {
	local n
	n=$(say "$OUT" | grep -nE "$1" | head -1 | cut -d: -f1)
	[ -n "$n" ] || fail "no line /$1/ in: $OUT"
	say "$n"
}
# inorder WHAT PATTERN...: the first lines of $OUT that match each pattern come
# in the order given.
inorder() {
	local what=$1 prev=0 n p
	shift
	for p in "$@"; do
		n=$(lineof "$p")
		[ "$n" -gt "$prev" ] || fail "$what: /$p/ is at line $n, not after line $prev: $OUT"
		prev=$n
	done
}

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
[ -n "$TOKEN_owner" ] || fail "token add printed no token"
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_node" ] || fail "token add --node $NODE printed no token"

if wants 1; then
	step "1. A retirement that completes for every kind"
	start "$D"
	at "$X/tenant.json" root >/dev/null
	at "$X/kind-note.json" demo >/dev/null
	at "$X/note.json" demo >/dev/null
	# A route needs a domain that obtains certificates. This one's DNS server and
	# certificate directory are addresses on this machine that nothing listens on.
	nx 0 secret set dns --tenant root < <(printf '%s' "not-a-real-tsig-key")
	at "$X/edge.json" root >/dev/null
	at "$X/page.json" demo >/dev/null
	fake "$WORK/f1" "$D"
	waitfor 20 converged view workload page --tenant demo --field outcome.state

	# 1. Nothing holds it: an object of a kind the tenant declared, a route with no
	# open diagnosis and a gateway nothing names are each retired by the delete's
	# own entry. The delete's outcome is converged, and no decision names the
	# object: no controller took part. node remove of a node nothing names leaves
	# its node object retired.
	# gone KIND NAME TENANT: delete it, and check all of the above.
	gone() {
		local id cs
		nx 0 get "$1" "$2" --tenant "$3" --field id
		id=$OUT
		nx 0 decisions --from 1.0 --target "$id"
		if [ "$1" = route ]; then
			say "$OUT" | grep -q 'insert diagnosis' && fail "route $2 has had a diagnosis; the step wants one with none: $OUT"
		fi
		nx 0 delete "$1" "$2" --tenant "$3"
		need "  retired $1 $2 $id rev " "delete $1 $2"
		has " waits for " && fail "delete $1 $2 waits for something: $OUT"
		cs=$(changeset)
		[ "$(state "$id")" = retired ] || fail "$1 $2 is $(state "$id") after its delete"
		case $(outcome "$cs") in "converged at "*) ;; *) fail "the outcome of the delete of $1 $2 is $(outcome "$cs")" ;; esac
		nx 0 decisions --from 1.0 --target "$id"
		say "$OUT" | grep -q 'tombstone\|outcome' && fail "a decision names $1 $2 after its delete: $OUT"
		nx any get "$1" "$2" --tenant "$3"
		[ "$CODE" != 0 ] || fail "get $1 $2 still finds a live one: $OUT"
		say "   delete $1 $2: retired in the delete's own entry, outcome converged, no decision"
	}
	say "1. nothing holds it:"
	gone note first demo
	gone route page demo
	gone gateway spare root
	"$BIN" token add --file "$TOK" --node spare-n >/dev/null || fail "token add --node spare-n"
	untilok 10 get node spare-n --tenant root --field id
	SN=$OUT
	"$BIN" token remove --file "$TOK" --node spare-n >/dev/null || fail "token remove --node spare-n"
	untilok 10 node remove spare-n
	need "retired node object spare-n" "node remove spare-n"
	need "removed spare-n" "node remove spare-n"
	[ "$(state "$SN")" = retired ] || fail "node spare-n's object is $(state "$SN") after node remove"
	say "   node remove spare-n: its node object $SN is retired"
	say "PASS 1.1"

	# 2. References kept: workload pg mounts volume db and runs on the fake node.
	# The node is stopped, so it reports nothing; pg is deleted. pg is retiring, and
	# still holds its reference to db.
	at "$X/pg.json" demo >/dev/null
	nx 0 get workload pg --tenant demo --field id
	PG=$OUT
	nx 0 get volume db --tenant demo --field id
	DB=$OUT
	waitfor 20 converged view workload pg --tenant demo --field outcome.state
	grep -q '^volume demo/db attached$' "$WORK/f1/log" || fail "the fake node has not reported db attached: $(cat "$WORK/f1/log")"
	kill -STOP "$FPID"
	nx 0 delete workload pg --tenant demo
	need "  retire workload pg $PG rev " "delete workload pg"
	C2=$(changeset)
	[ "$(state "$PG")" = retiring ] || fail "pg is $(state "$PG") after its delete"
	nx 0 get --id "$PG"
	need "mounts[0].volume -> db $DB" "get --id of the retiring pg"
	say "2. delete workload pg with its node stopped: pg is retiring; get --id still lists mounts[0].volume -> db $DB"
	say "PASS 1.2"

	# 3. An open item of ADR 0008: the delete of db is accepted while its only
	# referrer is retiring. It waits, and says for what. Nothing sets db aside.
	nx 0 delete volume db --tenant demo
	need "  retire volume db $DB rev " "delete volume db"
	need "db waits for workload pg $PG (retiring), through mounts[0].volume" "delete volume db"
	W3=$(say "$OUT" | grep ' waits for ')
	C3=$(changeset)
	[ "$(state "$DB")" = retiring ] || fail "db is $(state "$DB") after its delete"
	[ "$(outcome "$C3")" = progressing ] || fail "the outcome of the delete of db is $(outcome "$C3")"
	grep -q 'set aside' "$WORK/f1/log" && fail "the fake node's log sets a volume aside: $(cat "$WORK/f1/log")"
	nx 0 decisions --from 1.0 --target "$DB"
	say "$OUT" | grep -q 'aside\|tombstone' && fail "a decision sets db aside or retires it while pg is retiring: $OUT"
	say "3. delete volume db: accepted; $W3; db is retiring, its outcome progressing; no decision and no line of the node's log sets it aside"
	say "PASS 1.3"

	# 4. A retiring object's name is free, and it takes no new referrer: a new
	# workload mounting db is refused, a new volume db is made at once with another
	# identity, and explain tells the old one from it.
	nx 2 plan -f "$X/w3.json" --tenant demo
	need "error[R0304] w3.mounts[0].volume: w3 attaches volume db, which tenant root/demo does not have after this changeset" "a new workload mounting the retiring db"
	R4=$(say "$OUT" | grep 'error\[R0304\]')
	at "$X/db.json" demo >/dev/null
	nx 0 get volume db --tenant demo --field id
	DBN=$OUT
	[ "$DBN" != "$DB" ] || fail "the new volume db has the old identity $DB"
	nx 0 explain --id "$DB"
	need "volume db $DB: retiring; the name is now $DBN" "explain --id of the old db"
	say "4. $R4"
	say "   a new volume db is made at once ($DBN); explain --id of the old one: $(say "$OUT" | grep 'the name is now' | sed 's/^ *//')"
	say "PASS 1.4"

	# 5. Why it has not happened, from the store: what holds each.
	need "held by: workload pg $PG (retiring), through mounts[0].volume" "explain --id of the old db"
	H5a=$(say "$OUT" | grep 'held by: workload' | sed 's/^ *//')
	nx 0 explain --id "$PG"
	need "held by: instance pg/0, placed on node $NODE, which has not reported it stopped" "explain --id of pg"
	H5b=$(say "$OUT" | grep 'held by: ' | sed 's/^ *//')
	say "5. explain --id of the old db: $H5a"
	say "   explain --id of pg: $H5b"
	say "PASS 1.5"

	# 6. Dependents first. The node continues: it stops the instance, and only
	# then is told to set the volume aside. The decisions follow in that order,
	# both deletes' outcomes converge, and the retired pg holds no reference; as
	# of the index before its tombstone it held the one it had.
	L6=$(last)
	kill -CONT "$FPID"
	waitfor 30 retired get --id "$DB" --field state
	[ "$(state "$PG")" = retired ] || fail "pg is $(state "$PG") though db is retired"
	OUT=$(grep '^volume demo/db ' "$WORK/f1/log" | sed -n '/ attached$/,$p') # from when its instance ran
	inorder "the fake node's log" '^volume demo/db attached$' '^volume demo/db made: ' '^volume demo/db set aside for a later purge$'
	[ "$(say "$OUT" | grep -c 'set aside')" = 1 ] || fail "the fake node set db aside more than once: $OUT"
	[ "$(say "$OUT" | tail -1)" = "volume demo/db set aside for a later purge" ] || fail "the fake node's last line about db is not the set aside: $OUT"
	nx 0 decisions --from "$L6" --tenant demo
	inorder "the decisions after the node continued" \
		'controller:instances .*\[update instance pg/0 stopped' \
		'controller:retirement .*\[tombstone workload pg retired\]' \
		"controller:instances .*\\[update volume_node db node $NODE aside\\]" \
		'controller:retirement .*\[tombstone volume db retired\]'
	D6=$(say "$OUT" | grep -E 'controller:(instances|retirement)' | sed -E 's/^([0-9.]+) [^[]*(\[.*\])$/\1 \2/' | tr '\n' ' ')
	i=0
	until case $(outcome "$C2")/$(outcome "$C3") in "converged at "*/"converged at "*) true ;; *) false ;; esac; do
		i=$((i + 1))
		[ $i -gt 100 ] && fail "the deletes' outcomes are $(outcome "$C2") and $(outcome "$C3")"
		sleep 0.1
	done
	nx 0 get --id "$PG"
	has "references" && fail "the retired pg still lists references: $OUT"
	nx 0 get --id "$PG" --field index
	T6=$OUT
	PREV=$(say "$T6" | awk -F. '{ printf "%s.%d", $1, $2 - 1 }')
	nx 0 get --id "$PG" --at "$PREV"
	need "mounts[0].volume -> db $DB" "get --id of pg --at $PREV, the index before its tombstone"
	need "state      retiring" "get --id of pg --at $PREV"
	nx 0 get --id "$DB" --at "$PREV" --field state
	[ "$OUT" = retiring ] || fail "at $PREV, the index before pg's tombstone, db was $OUT"
	say "6. the node continued. Its log of db, from when pg ran: $(grep '^volume demo/db ' "$WORK/f1/log" | sed -n '/ attached$/,$p' | sed 's/^volume demo\/db //' | tr '\n' ';')"
	say "   decisions: $D6"
	say "   both deletes' outcomes converged; get --id of pg lists no reference; --at $PREV (before its tombstone at $T6): mounts[0].volume -> db $DB, and db retiring"
	say "PASS 1.6"

	# 7. One changeset: pg2 and its volume db2 deleted together, the volume written
	# first, while the node is stopped. The same order follows.
	at "$X/pg2.json" demo >/dev/null
	nx 0 get workload pg2 --tenant demo --field id
	PG2=$OUT
	nx 0 get volume db2 --tenant demo --field id
	DB2=$OUT
	waitfor 20 converged view workload pg2 --tenant demo --field outcome.state
	i=0
	until grep -q '^volume demo/db2 attached$' "$WORK/f1/log"; do
		i=$((i + 1))
		[ $i -gt 100 ] && fail "the fake node has not reported db2 attached: $(cat "$WORK/f1/log")"
		sleep 0.1
	done
	kill -STOP "$FPID"
	nx 0 apply -f "$X/drop-pg2.json" --tenant demo
	need "  retire workload pg2 $PG2 rev " "the delete of pg2 and db2"
	need "  retire volume db2 $DB2 rev " "the delete of pg2 and db2"
	need "db2 waits for workload pg2 $PG2 (retiring), through mounts[0].volume" "the delete of pg2 and db2"
	C7=$(changeset)
	[ "$(state "$PG2")/$(state "$DB2")" = retiring/retiring ] || fail "pg2 and db2 are $(state "$PG2") and $(state "$DB2")"
	L7=$(last)
	sleep 1
	nx 0 decisions --from "$L7" --tenant demo
	say "$OUT" | grep -q 'aside\|tombstone' && fail "a decision set db2 aside or retired something while the node is stopped: $OUT"
	kill -CONT "$FPID"
	waitfor 30 retired get --id "$DB2" --field state
	[ "$(state "$PG2")" = retired ] || fail "pg2 is $(state "$PG2") though db2 is retired"
	OUT=$(grep '^volume demo/db2 ' "$WORK/f1/log" | sed -n '/ attached$/,$p')
	inorder "the fake node's log" '^volume demo/db2 attached$' '^volume demo/db2 made: ' '^volume demo/db2 set aside for a later purge$'
	nx 0 decisions --from "$L7" --tenant demo
	inorder "the decisions after the node continued" \
		'controller:instances .*\[update instance pg2/0 stopped' \
		'controller:retirement .*\[tombstone workload pg2 retired\]' \
		"controller:instances .*\\[update volume_node db2 node $NODE aside\\]" \
		'controller:retirement .*\[tombstone volume db2 retired\]'
	D7=$(say "$OUT" | grep -E 'controller:(instances|retirement)' | sed -E 's/^([0-9.]+) [^[]*(\[.*\])$/\1 \2/' | tr '\n' ' ')
	say "7. pg2 and db2 deleted in one changeset ($C7), the node stopped: both retiring, and nothing set aside; after it continued: $D7"
	say "PASS 1.7"
	nx 0 status --field failed_entries
	[ "$OUT" = 0 ] || fail "failed_entries is $OUT"
	stopfake
	stop
	nested_reads

	# 8. A node that stays away. With a progress deadline of 6 s, a workload is
	# deleted while its node is stopped. Past the deadline its delete's outcome
	# reads failed, and the reason names the instance and the node; the workload is
	# still retiring. node remove then stops the instance by decision, and the
	# workload retires. The outcome stays failed.
	D=$WORK/s8
	start "$D" --progress-deadline 6s
	at "$X/tenant.json" root >/dev/null
	at "$X/slow.json" demo >/dev/null
	nx 0 get workload slow --tenant demo --field id
	SLOW=$OUT
	fake "$WORK/f8" "$D"
	waitfor 20 converged view workload slow --tenant demo --field outcome.state
	kill -STOP "$FPID"
	nx 0 delete workload slow --tenant demo
	need "  retire workload slow $SLOW rev " "delete workload slow"
	C8=$(changeset)
	i=0
	until case $(outcome "$C8") in "failed at "*) true ;; *) false ;; esac; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the outcome of the delete of slow is $(outcome "$C8") 30 s after it, with a progress deadline of 6 s"
		sleep 0.1
	done
	O8=$(outcome "$C8")
	case $O8 in *"held by instance slow/0, placed on node $NODE, which has not reported it stopped"*) ;; *) fail "the failed outcome does not name the instance and the node: $O8" ;; esac
	[ "$(state "$SLOW")" = retiring ] || fail "slow is $(state "$SLOW") after its delete's outcome failed"
	"$BIN" token remove --file "$TOK" --node "$NODE" >/dev/null || fail "token remove --node $NODE"
	untilok 10 node remove "$NODE"
	need "removed $NODE" "node remove $NODE"
	waitfor 20 retired get --id "$SLOW" --field state
	nx 0 decisions --from 1.0 --target "$SLOW"
	need "node $NODE was removed" "the decisions about slow"
	inorder "the decisions about slow" 'controller:outcomes .*\[update outcome slow failed\]' \
		'controller:instances .*node '"$NODE"' was removed.*\[update instance slow/0 stopped' \
		'controller:retirement .*\[tombstone workload slow retired\]'
	S8=$(say "$OUT" | grep 'was removed' | sed -E 's/^([0-9.]+) controller:instances workload slow: /\1 /')
	sleep 1
	case $(outcome "$C8") in "failed at "*) ;; *) fail "the delete's outcome is $(outcome "$C8") after slow retired; a failed outcome stays failed" ;; esac
	nx 0 status --field failed_entries
	[ "$OUT" = 0 ] || fail "failed_entries is $OUT"
	say "8. the delete of slow, its node stopped: outcome $O8"
	say "   slow still retiring; node remove $NODE: $S8"
	say "   slow is retired; the outcome is still failed"
	say "PASS 1.8"
	kill -9 "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
	stop
	nested_reads

	# 9. The store's conformance check, with its case for a retirement, and the
	# seed's pin.
	OUT=$(NEXTGEN_READ_CHECK="$WORK/conf.nested" "$BIN" debug conformance --dir "$WORK/conf" 2>"$WORK/conf.err") ||
		fail "debug conformance: $OUT $(grep -v '^raft' "$WORK/conf.err" | tail -3)"
	need "ok retirement" "debug conformance"
	[ "$(wc -l <"$WORK/conf.nested" | tr -d ' ')" = 1 ] || fail "the conformance run reported other nested reads than its own check's: $(cat "$WORK/conf.nested")"
	C9=$(say "$OUT" | grep '^ok ' | tr '\n' ' ')
	OUT=$("$BIN" debug seed --check 2>&1) || fail "debug seed --check: $OUT"
	need "ok sha256:" "debug seed --check"
	say "9. debug conformance: $C9"
	say "   debug seed --check: $OUT"
	say "PASS 1.9"
fi

if wants 2; then
	step "2. The runtime: controllers run on declared reads, reports and due times"
	D=$WORK/s2
	# Step 1 removes the node's token (its sub-step 8), so the node is given a new one.
	"$BIN" token remove --file "$TOK" --node "$NODE" >/dev/null 2>&1
	TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
	[ -n "$TOKEN_node" ] || fail "token add --node $NODE printed no token"
	fig() { nx 0 status --field "$1"; say "$OUT"; }
	# wl NAME V [MORE]: write a changeset that puts workload NAME with env V (and MORE,
	# further fields as JSON); prints the file.
	wl() {
		local f="$WORK/wl-$1-$2${3:+-more}.json"
		printf '{"changes": [{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37", "env": {"V": "%s"}%s}}]}\n' "$1" "$2" "${3:-}" >"$f"
		say "$f"
	}
	gen() { nx 0 view workload "$1" --tenant demo --field instance.generation; say "$OUT"; }
	# The fake node: crash exits 1 every time, every other workload runs.
	fake2() {
		mkdir -p "$1"
		NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$1" --script "crash=exit:1" --time-scale "$SCALE" >>"$1/log" 2>&1 &
		FPID=$!
	}
	start "$D"
	ADDR=$(cat "$D/nextgen.addr")
	at "$X/tenant.json" root >/dev/null
	at "$X/kind-note.json" demo >/dev/null

	# 1. The declarations and the order derived from them.
	nx 0 controllers --order
	ORDER=$(say "$OUT" | tr '\n' ' ')
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 10 ] || fail "controllers --order does not list ten: $OUT"
	inorder "the derived order" '^controller:instances$' '^controller:outcomes$' '^controller:retirement$'
	inorder "the derived order" '^controller:diagnoses$' '^controller:outcomes$'
	[ "$(say "$OUT" | tail -1)" = controller:retirement ] || fail "a controller runs after retirement: $OUT"
	nx 0 controllers
	need "controller:instances: runs runtime, declaration revision 1." "controllers"
	need "    acts on: workload, volume" "controllers"
	need "    reads: instance [(exists) workload generation" "controllers"
	need "by field:workload (its own rows)" "controllers"
	need "    observes: instance.readiness, instance.state, instance.execution, volume.state, node.session" "controllers"
	need "    writes: instance, placement, volume_node" "controllers"
	need "    waits: instance.due_ms (field, running clock)" "controllers"
	need "    waits: outcome (entry, running clock, progress_deadline)" "controllers"
	need "controller:retirement: runs runtime" "controllers"
	need "controller:records: runs timed" "controllers"
	say "1. the derived order: $ORDER"
	say "   each prints what it acts on, reads, observes, writes and waits for, and its declaration's revision"
	say "PASS 2.1"

	# 2. A declaration from a person is checked as registration checks it, and then
	# refused: a cycle names every edge of it, a field that does not exist is named, and
	# one with no fault is refused as not built. Nothing is written.
	L0=$(last)
	nx any apply -f "$X/controller-cycle.json" --tenant root
	[ "$CODE" != 0 ] || fail "a declaration that makes a cycle was accepted: $OUT"
	need "P0801" "the cycle"
	need "loop writes instance, which " "the cycle"
	need "outcomes writes outcome, which loop reads" "the cycle"
	C2=$(say "$OUT" | grep P0801 | head -1)
	nx any apply -f "$X/controller-nofield.json" --tenant root
	[ "$CODE" != 0 ] || fail "a declaration that reads a field that does not exist was accepted: $OUT"
	need "P0802" "the missing field"
	need 'kind workload has no field "nosuch"' "the missing field"
	N2=$(say "$OUT" | grep P0802 | head -1)
	nx any apply -f "$X/controller-fine.json" --tenant root
	[ "$CODE" != 0 ] || fail "a declaration from a person was accepted: $OUT"
	need "P0803" "the faultless declaration"
	F2=$(say "$OUT" | grep P0803 | head -1)
	[ "$(last)" = "$L0" ] || fail "the last index moved from $L0 to $(last) over three refused declarations"
	say "2. $C2"
	say "   $N2"
	say "   $F2"
	say "   the last index did not move ($L0)"
	say "PASS 2.2"

	# 6 (run first, it sets the scene). A workload converges about one settle time
	# after its first ready report: the due time is computed from that report, and
	# the decision names the report it then read.
	fake2 "$WORK/f2"
	B0=$(last)
	at "$(wl web 1)" demo >/dev/null
	waitfor 30 converged view workload web --tenant demo --field outcome.state
	nx 0 decisions --from "$B0" --tenant demo --workload web --controller controller:outcomes --cause
	need "ready for" "the convergence of web"
	need "report " "the convergence of web"
	need "declaration revision 1." "the convergence of web"
	C6=$(say "$OUT" | grep 'cause: ' | tail -1)
	case $C6 in *"the due time of outcome.state (report)"* | *"a report of instance.readiness"*) ;; *) fail "web converged on neither a due time from a report nor a report: $OUT" ;; esac
	nx 0 decisions --from "$B0" --tenant demo --workload web --controller controller:instances --cause
	need "first placement" "the placement of web"
	need "cause: a change at " "the placement of web"

	# 3. At rest nothing runs: over 30 s the invocations and the store reads by
	# controllers do not move, and no due time is registered. The node goes on
	# sending the same report all the while.
	sleep 2
	I0=$(fig controller_invocations)
	R0=$(fig controller_store_reads)
	nx 0 waits
	[ -z "$OUT" ] || fail "a due time is registered at rest: $OUT"
	sleep 30
	I1=$(fig controller_invocations)
	R1=$(fig controller_store_reads)
	[ "$I1" = "$I0" ] || fail "invocations moved from $I0 to $I1 over 30 s at rest"
	[ "$R1" = "$R0" ] || fail "store reads by controllers moved from $R0 to $R1 over 30 s at rest"
	say "3. at rest for 30 s: invocations $I0 -> $I1, store reads by controllers $R0 -> $R1, no due time registered"
	say "PASS 2.3"

	# 4. A change invokes its readers, and no one else. An env change restarts the
	# instance, and the decision's cause is that change: its index, the workload,
	# an index read at or after it, and the declaration's revision. A change to a
	# field instances did not declare (ready_within) does not invoke it; diagnoses,
	# which declared it, is invoked.
	G0=$(gen web)
	B0=$(last)
	IDX=$(at "$(wl web 2)" demo)
	waitfor 20 $((G0 + 1)) view workload web --tenant demo --field instance.generation
	nx 0 decisions --from "$B0" --tenant demo --workload web --controller controller:instances --cause
	need "needs a new generation" "the restart of web"
	need "cause: a change at 1.${IDX#*.} to workload web (" "the restart of web"
	need "declaration revision 1." "the restart of web"
	C4=$(say "$OUT" | grep 'cause: a change at 1\.'"${IDX#*.}"' ' | head -1)
	RA=$(say "$C4" | sed -n 's/.*; read at [0-9]*\.\([0-9]*\);.*/\1/p')
	[ "${RA:-0}" -ge "${IDX#*.}" ] || fail "the restart read at ${RA:-nothing}, before the change at ${IDX#*.}: $C4"
	waitfor 30 converged view workload web --tenant demo --field outcome.state
	sleep 1
	NI=$(fig invoked_instances)
	ND=$(fig invoked_diagnoses)
	at "$(wl web 2 ', "ready_within": "45s"')" demo >/dev/null
	sleep 2
	[ "$(fig invoked_instances)" = "$NI" ] || fail "a change to ready_within invoked instances: $NI -> $(fig invoked_instances)"
	[ "$(fig invoked_diagnoses)" -gt "$ND" ] || fail "a change to ready_within did not invoke diagnoses ($ND)"
	[ "$(gen web)" = $((G0 + 1)) ] || fail "web restarted on a change to ready_within"
	say "4. env change at ${IDX#*.}: $C4"
	say "   a change to ready_within: instances not invoked ($NI), diagnoses invoked ($ND -> $(fig invoked_diagnoses))"
	say "PASS 2.4"

	# 5. A due time. crash exits every time, so it backs off; the due time of its
	# restart is a field of the decision, and `waits` lists it. The server is
	# killed with 5 s or more of the backoff left. A second after the start the
	# same due time is listed again, read from the store, with a second or more
	# left, and crash has not restarted. The restart then comes once, and its
	# cause is that due time: a start that lost the wait and restarted at once
	# fails here three ways.
	B0=$(last)
	at "$(wl crash 1)" demo >/dev/null
	n=0
	while :; do
		nx 0 waits
		W=$(say "$OUT" | grep '^controller:instances crash ' | grep '(instance.due_ms, field)' | head -1)
		IN=$(say "$W" | sed -n 's/.*, in \([0-9][0-9]*\) ms .*/\1/p')
		[ "${IN:-0}" -ge 5000 ] && break
		n=$((n + 1))
		[ $n -gt 600 ] && fail "crash never waited 5 s or more for a restart: $OUT"
		sleep 0.1
	done
	DUE=$(say "$W" | sed -n 's/.*: due at \([0-9][0-9]*\) ms .*/\1/p')
	G5=$(gen crash)
	B5=$(last)
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	start "$D" --listen "$ADDR"
	sleep 1
	nx 0 waits
	W2=$(say "$OUT" | grep '^controller:instances crash ' | grep '(instance.due_ms, field)' | head -1)
	case $W2 in *": due at $DUE ms "*) ;; *) fail "a second after the start the due time $DUE is not registered again (it had $IN ms left before the kill): ${W2:-no wait for crash} $OUT" ;; esac
	IN2=$(say "$W2" | sed -n 's/.*, in \([0-9][0-9]*\) ms .*/\1/p')
	[ "${IN2:-0}" -ge 1000 ] || fail "a second after the start the wait has ${IN2:-no} ms left; it had $IN before the kill: $W2"
	[ "$(gen crash)" = "$G5" ] || fail "crash restarted at the start, with $IN2 ms of its backoff left"
	waitfor 30 $((G5 + 1)) view workload crash --tenant demo --field instance.generation
	nx 0 decisions --from "$B5" --tenant demo --workload crash --controller controller:instances --cause
	R5=$(say "$OUT" | grep -A1 'restart after backoff' | grep 'cause: ' | head -1)
	case $R5 in *"the due time of instance.due_ms (field), $DUE ms on the running clock"*) ;; *) fail "the restart's cause is not the due time $DUE: $OUT" ;; esac
	[ "$(say "$OUT" | grep -c 'restart after backoff')" = 1 ] || fail "more than one restart for one backoff: $OUT"
	say "5. before kill -9: $W"
	say "   a second after the start, crash not restarted: $W2"
	say "   the restart: $R5"
	say "PASS 2.5"
	nx 0 delete workload crash --tenant demo
	CR=$(say "$OUT" | sed -n 's/^  retire workload crash \([^ ]*\) .*/\1/p')
	[ -n "$CR" ] || fail "delete crash did not begin a retirement: $OUT"
	n=0
	until [ "$(state "$CR")" = retired ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && fail "crash did not retire: $(state "$CR")"
		sleep 0.1
	done
	say "6. web converged: $C6"
	say "PASS 2.6"

	# 8, first half. With every trigger delivered the audit scan decides nothing.
	T10="$WORK/t10-1.json"
	T10B="$WORK/t10-2.json"
	for v in 1 2; do
		{
			printf '{"changes": ['
			for i in 0 1 2 3 4 5 6 7 8 9; do
				[ $i = 0 ] || printf ','
				printf '{"op": "put", "kind": "workload", "name": "t%s", "fields": {"image": "docker.io/library/busybox:1.37", "env": {"V": "%s"}}}' "$i" "$v"
			done
			printf ']}\n'
		} >"$WORK/t10-$v.json"
	done
	at "$T10" demo >/dev/null
	for w in a b c; do at "$(wl $w 1)" demo >/dev/null; done
	for w in t0 t1 t2 t3 t4 t5 t6 t7 t8 t9 a b c; do waitfor 60 converged view workload "$w" --tenant demo --field outcome.state; done
	sleep 1
	# 4, again, now that fourteen workloads are at rest: a change to one workload's
	# row invokes its readers for that workload and for no other. One invocation
	# for each of the fourteen would be fourteen or more.
	NI=$(fig invoked_instances)
	ND=$(fig invoked_diagnoses)
	NA=$(fig controller_invocations)
	at "$(wl web 2 ', "ready_within": "50s"')" demo >/dev/null
	waitfor 30 converged view workload web --tenant demo --field outcome.state
	sleep 2
	D4=$(($(fig invoked_diagnoses) - ND))
	A4=$(($(fig controller_invocations) - NA))
	[ "$(fig invoked_instances)" = "$NI" ] || fail "with fourteen workloads, a change to web's ready_within invoked instances: $NI -> $(fig invoked_instances)"
	[ "$D4" -ge 1 ] || fail "with fourteen workloads, a change to web's ready_within did not invoke diagnoses"
	[ "$A4" -lt 14 ] || fail "a change to web's ready_within made $A4 invocations with fourteen workloads at rest ($D4 of diagnoses): its readers were invoked for other objects than web"
	say "   4, with fourteen workloads at rest: a change to web's ready_within made $A4 invocations ($D4 of diagnoses, none of instances), fewer than one a workload"
	nx 0 audit
	need "controller:instances: " "the audit scan"
	has "C0102" && fail "the audit scan made a decision on a server with no fault: $OUT"
	A8=$(say "$OUT" | tr '\n' ';')
	[ "$(fig audit_decisions)" = 0 ] || fail "status counts $(fig audit_decisions) audit decisions on a server with no fault"
	stop

	# The same store, with test faults: the feed stops at a change to a row named
	# stallmark until the store has applied 2,400 more entries; the feed's read of
	# the store fails three times at the change to t5; instances' change triggers
	# for a are dropped; its invocations for b read a field it did not declare; and
	# its first for c proposes a row of a kind it did not declare.
	export NEXTGEN_TEST_CONTROLLER_FAULT="runtime:stall-feed:stallmark:2400,runtime:fail-read:t5:3,instances:drop-changes:a,instances:undeclared-read:b,instances:undeclared-write:c"
	start "$D" --listen "$ADDR"
	unset NEXTGEN_TEST_CONTROLLER_FAULT

	# 9, the write. Admission refuses the row in commit order, and nothing is written.
	n=0
	until [ "$(fig undeclared_writes_refused)" = 1 ]; do
		n=$((n + 1))
		[ $n -gt 100 ] && fail "the undeclared write was not refused: $(grep D0108 "$D.out" | tail -1)"
		sleep 0.1
	done
	W9=$(grep 'D0108' "$D.out" | head -1)
	case $W9 in *"controller:instances did not declare that it writes dns_record"*) ;; *) fail "the refusal does not name the controller and the kind: $W9" ;; esac
	nx 0 decisions --from 1.0 --tenant demo --kind dns_record --count
	[ "$OUT" = 0 ] || fail "a decision wrote a dns_record: $OUT"

	# 7. The feed falls more than 1,024 entries behind. It is resumed once, from
	# the last entry it handled, and nothing is read again: no scan, and no
	# invocation with a reset as its trigger. The ten workloads change only after
	# more than 1,300 entries have been written with the feed standing still: past
	# the 1,024 entries the store keeps for a subscriber and the 256 changes of the
	# subscription's buffer, so the store has closed the feed and holds none of
	# what follows for it. A resume from anywhere but the last entry handled loses
	# their changes. All ten reach their new generation, and the audit scan then
	# decides nothing. On the way the feed's read of the store fails three times
	# at the change to t5 (a test fault): it is tried again, counted, and logged,
	# and t5 restarts like the others.
	sleep 1
	FR=$(fig feed_resumes)
	FS=$(fig feed_scans)
	L7=$(last)
	printf '{"changes": [{"op": "put", "kind": "note", "name": "stallmark", "fields": {"text": "the feed stops here"}}]}\n' >"$WORK/stallmark.json"
	at "$WORK/stallmark.json" demo >/dev/null
	WROTE=0
	n=0
	# written N: load notes until more than N entries are written since the feed stopped.
	written() {
		until [ "$WROTE" -gt "$1" ]; do
			n=$((n + 1))
			[ $n -gt 30 ] && fail "only $WROTE entries were written while the feed stood still; the step needs more than $1"
			NEXTGEN_TOKEN=$TOKEN_owner "$BIN" load --tenant demo --kind note --concurrency 16 --duration 3s --prefix "n$n" --dir "$D" >"$WORK/load.out" 2>&1 || fail "load: $(tail -3 "$WORK/load.out")"
			L7B=$(last)
			WROTE=$((${L7B#*.} - ${L7#*.}))
		done
	}
	written 1300
	BEHIND=$WROTE
	at "$T10B" demo >/dev/null
	sleep 1
	[ "$(fig feed_resumes)" = "$FR" ] || fail "the feed went on before the ten workloads changed, $BEHIND entries after it stopped; the step needs them changed while it stands still"
	[ "$(gen t0)" = 1 ] || fail "t0 is at generation $(gen t0) while the feed stands still"
	written 2450
	for w in t0 t1 t2 t3 t4 t5 t6 t7 t8 t9; do waitfor 90 2 view workload "$w" --tenant demo --field instance.generation; done
	[ "$(fig feed_resumes)" = $((FR + 1)) ] || fail "the feed was resumed $(($(fig feed_resumes) - FR)) times, not once"
	[ "$(fig feed_scans)" = "$FS" ] || fail "the feed fell back to a scan: $FS -> $(fig feed_scans)"
	[ "$(fig invocations_reset)" = 0 ] || fail "$(fig invocations_reset) invocations had a reset as their trigger"
	grep -q 'the change feed was closed; resumed after' "$D.out" || fail "the server's log has no line for the resume"
	[ "$(fig feed_read_retries)" = 3 ] || fail "the feed's read of the store was tried again $(fig feed_read_retries) times, not the 3 the fault asks for"
	R7=$(grep 'the change feed could not read the store for the change at .* to t5 ' "$D.out" | head -1)
	[ -n "$R7" ] || fail "the server's log has no line for the feed's failed read at t5"
	for w in t0 t1 t2 t3 t4 t5 t6 t7 t8 t9; do waitfor 60 converged view workload "$w" --tenant demo --field outcome.state; done
	nx any audit
	[ "$CODE" = 0 ] || fail "after the resume the audit scan did not end clean, so a change was lost: $OUT"
	say "7. the feed stood still for $WROTE entries, and t0 to t9 changed $BEHIND entries in: resumed once ($(grep 'the change feed was closed' "$D.out" | head -1 | cut -d' ' -f2-)), no scan, t0 to t9 at generation 2, and a clean audit scan"
	say "   the feed's read failed 3 times at t5's change and was tried again: feed_read_retries 3; $(say "$R7" | cut -d' ' -f2-)"
	say "PASS 2.7"

	# 8, second half. instances' change triggers for a are dropped, so its env
	# change does nothing. The audit scan finds it, exits non-zero naming the
	# controller and the workload, and the decision's cause reads audit scan.
	for w in t0 t1 t2 t3 t4 t5 t6 t7 t8 t9; do waitfor 60 converged view workload "$w" --tenant demo --field outcome.state; done
	GA=$(gen a)
	BA=$(last)
	at "$(wl a 2)" demo >/dev/null
	sleep 3
	[ "$(gen a)" = "$GA" ] || fail "a restarted though instances' change triggers for it are dropped"
	nx any audit
	[ "$CODE" != 0 ] || fail "the audit scan exited 0 with a trigger missed: $OUT"
	need "error[C0102] controller:instances decided for a (" "the audit scan"
	M8=$(say "$OUT" | grep 'C0102' | head -1 | sed 's/^ *//')
	waitfor 20 $((GA + 1)) view workload a --tenant demo --field instance.generation
	nx 0 decisions --from "$BA" --tenant demo --workload a --controller controller:instances --cause
	need "cause: the audit scan; read at " "the audit scan's decision"
	AD=$(fig audit_decisions)
	[ "$AD" -ge 1 ] || fail "status counts no audit decision"
	say "8. no fault: $A8"
	say "   change triggers dropped: $M8"
	say "   its cause: $(say "$OUT" | grep 'cause: the audit scan' | head -1 | sed 's/^ *//'); status counts $AD"
	say "PASS 2.8"

	# 9, the read. An invocation that reads a field outside its declaration fails
	# with C0101 and proposes nothing: b's env change restarts nothing.
	GB=$(gen b)
	at "$(wl b 2)" demo >/dev/null
	sleep 3
	[ "$(gen b)" = "$GB" ] || fail "b restarted though its invocation read outside its declaration"
	R9=$(grep 'error\[C0101\] controller:instances: the invocation for workload b read workload\.' "$D.out" | tail -1)
	[ -n "$R9" ] || fail "the server's log has no C0101 for b: $(grep C0101 "$D.out" | tail -2)"
	[ "$(fig undeclared_reads)" -ge 1 ] || fail "status counts no undeclared read"
	OTHER=$(grep 'error\[C0101\]' "$D.out" | grep -v 'the invocation for workload b ' | head -3)
	[ -z "$OTHER" ] || fail "a controller read outside its declaration with no fault asked for: $OTHER"
	say "9. $(say "$R9" | cut -d' ' -f2-)"
	say "   $(say "$W9" | sed 's/.*\(error\[D0108\][^(]*\).*/\1/')"
	say "PASS 2.9"
	kill -9 "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
	stop
	nested_reads
	say "10. stage 2's script is run on its own: scripts/stage2.sh, with the audit scan before each server stops"
fi

if wants 3; then
	step "3. Why a controller has not acted: explain's controllers section"
	D=$WORK/s3
	"$BIN" token remove --file "$TOK" --node "$NODE" >/dev/null 2>&1
	TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
	[ -n "$TOKEN_node" ] || fail "token add --node $NODE printed no token"
	# w3 NAME V: write a changeset that puts workload NAME with env V; prints the file.
	w3() {
		local f="$WORK/w3-$1-$2.json"
		printf '{"changes": [{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37", "env": {"V": "%s"}}}]}\n' "$1" "$2" >"$f"
		say "$f"
	}
	fig3() { nx 0 status --field "$1"; say "$OUT"; }
	# ctl NAME: the lines of $OUT under "controller:NAME" in the controllers section.
	ctl() { say "$OUT" | awk -v c="      controller:$1" '$0 == c { on = 1; next } /^      controller:/ { on = 0 } on'; }
	# ctlneed NAME TEXT WHAT: controller NAME's lines hold TEXT.
	ctlneed() {
		case $(ctl "$1") in *"$2"*) ;; *) fail "$3: controller:$1's lines lack \"$2\": $(ctl "$1")" ;; esac
	}
	# answer: the controllers section of $OUT as it must read after a restart: without the
	# read point's line, without what this run's memory holds, and without how long is left.
	answer() {
		say "$OUT" | sed -n '/^    controllers, in the order they run/,$p' | sed 1d | grep -v "this run's memory: " |
			sed -E 's/, (in [0-9]+ ms|[0-9]+ ms ago, so its invocation is due) \(the due time/ (the due time/'
	}
	# same SECONDS WANT WHAT ID [FILTER]: explain --id ID reads WANT (an answer, through
	# FILTER) within SECONDS: the start's invocations run first.
	same() {
		local n=$(($1 * 10)) got
		while :; do
			nx 0 explain --id "$4"
			got=$(answer | ${5:-cat})
			[ "$got" = "$2" ] && return 0
			n=$((n - 1))
			[ $n -le 0 ] && fail "after a restart, explain --id of $3 does not read as before it. Before: $2 After: $got"
			sleep 0.1
		done
	}
	nodiag() { awk '/^      controller:/ { on = ($0 == "      controller:diagnoses") } !on'; }
	inv() { ctl "$1" | sed -n 's/.*, as invocation \([0-9][0-9]*\) for this object$/\1/p'; }
	fake3() {
		mkdir -p "$1"
		NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$1" --script "crash=exit:1,flappy=flap:400ms/400ms" --time-scale "$SCALE" >>"$1/log" 2>&1 &
		FPID=$!
	}
	# limit3 SECONDS WHAT: a time limit. A build whose explain applied what it
	# evaluates would propose a decision from inside a read, and the command
	# would not return. Past SECONDS the server of this step is killed, so that
	# the command returns, and the step fails. The limiter's process is $LIM.
	limit3() {
		(
			sleep "$1" &
			trap 'kill $! 2>/dev/null; exit 0' TERM
			wait $!
			kill -0 $$ 2>/dev/null || exit 0
			say "FAIL in step \"$STEP\": $2 did not end within $1 s: a command it runs does not return. The server is killed so that it does" >&2
			pkill -9 -f "server --dir $D " 2>/dev/null
		) &
		LIM=$!
	}
	limit3 300 "step 3"
	LIM3=$LIM
	start "$D"
	ADDR=$(cat "$D/nextgen.addr")
	at "$X/tenant.json" root >/dev/null

	# 1. No node. A workload is applied with no node enrolled. Each controller that
	# acts on a workload says, from its own function evaluated at the read point:
	# instances waits for a node with a session; diagnoses has nothing to do, with
	# no instance; outcomes waits until the progress deadline, with the time;
	# retirement has nothing to do, the workload is live. No controller has made a
	# decision about it, so the store holds nothing to read back.
	at "$(w3 lonely 1)" demo >/dev/null
	nx 0 get workload lonely --tenant demo --field id
	LON=$OUT
	sleep 1
	nx 0 explain --id "$LON"
	need "    controllers, in the order they run for this object. Read point: index 1." "explain --id of lonely"
	need "      not at rest: controller:instances waits on a declared read" "explain --id of lonely"
	OUT1=$OUT
	OUT=$(say "$OUT1" | grep '^      controller:')
	inorder "the controllers of a workload" '^      controller:instances$' '^      controller:diagnoses$' '^      controller:outcomes$' '^      controller:retirement$'
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 4 ] || fail "explain lists other controllers than the four that act on a workload: $OUT"
	OUT=$OUT1
	for c in instances diagnoses outcomes retirement; do ctlneed $c "from the store: it has made no decision about this object" "lonely, no node"; done
	ctlneed instances "evaluated now, not applied: waiting for a node with a session that offers isolation class sandbox" "lonely, no node"
	ctlneed instances "No due time: the wait ends with a change to node.session, an observation it declared" "lonely, no node"
	ctlneed diagnoses "evaluated now, not applied: nothing to do: lonely has no instance" "lonely, no node"
	ctlneed outcomes "(the due time of outcome, entry form): lonely: rev 1.1 fails if not converged within" "lonely, no node"
	ctlneed retirement "evaluated now, not applied: nothing to do: lonely is live" "lonely, no node"
	T1=$(ctl outcomes | sed -n 's/.*evaluated now, not applied: waiting until \([0-9][0-9]*\) ms on the running clock, in \([0-9][0-9]*\) ms .*/\1 ms, in \2 ms/p')
	[ -n "$T1" ] || fail "outcomes names no time for the progress deadline: $(ctl outcomes)"
	nx 0 waits
	need "controller:outcomes lonely $LON: due at ${T1%% *} ms" "waits, beside explain's time for the progress deadline"
	nx 0 decisions --from 1.0 --target "$LON" --count
	[ "$OUT" = 0 ] || fail "$OUT decisions name lonely, which no controller has acted on"
	OUT=$OUT1
	say "1. lonely, applied with no node enrolled; no decision names it. explain --id:"
	say "   $(say "$OUT" | grep '^      not at rest' | sed 's/^ *//')"
	for c in instances diagnoses outcomes retirement; do say "   controller:$c: $(ctl $c | grep 'evaluated now' | sed 's/^ *evaluated now, not applied: //')"; done
	say "PASS 3.1"

	# 8. The order invocations really happened in, from this run's memory: the
	# four were invoked for lonely as its invocations 1 to 4, in the derived order.
	# A change to its env then invokes the three that declared that field, again in
	# the derived order, and not retirement, which did not declare it.
	I8="$(inv instances) $(inv diagnoses) $(inv outcomes) $(inv retirement)"
	[ "$I8" = "1 2 3 4" ] || fail "the four controllers were not invoked for lonely as its invocations 1 2 3 4, in the derived order: $I8: $OUT"
	at "$(w3 lonely 2)" demo >/dev/null
	sleep 1
	nx 0 explain --id "$LON"
	J8="$(inv instances) $(inv diagnoses) $(inv outcomes) $(inv retirement)"
	[ "$J8" = "5 6 7 4" ] || fail "after a change to lonely's env the invocations are $J8, not 5 6 7 4 (instances, diagnoses and outcomes in the derived order; retirement not invoked): $OUT"
	say "8. this run's memory: lonely's invocations were instances, diagnoses, outcomes, retirement as numbers $I8; after a change to its env, $J8"
	say "PASS 3.8"

	# 4, first half. The server is killed with kill -9 and started. The answer for
	# lonely is the same but for the read point: it is evaluated from the store,
	# and no decision or memory was needed for it.
	A1=$(answer)
	R1=$(say "$OUT" | grep 'Read point: ' | sed 's/.*Read point: //')
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	start "$D" --listen "$ADDR"
	same 10 "$A1" lonely "$LON"
	say "4. kill -9 and a start with no node: explain --id of lonely reads the same. Read point before: $R1"
	say "   after: $(say "$OUT" | grep 'Read point: ' | sed 's/.*Read point: //')"

	# 5. At rest. With a node, lonely converges. It prints as at rest, and each
	# controller that decided shows its last decision with its cause, from the store.
	fake3 "$WORK/f3"
	at "$X/pg.json" demo >/dev/null
	nx 0 get workload pg --tenant demo --field id
	PG=$OUT
	nx 0 get volume db --tenant demo --field id
	DB=$OUT
	for w in b c; do at "$(w3 $w 1)" demo >/dev/null; done
	for w in lonely pg b c; do waitfor 30 converged view workload "$w" --tenant demo --field outcome.state; done
	sleep 1
	nx 0 explain --id "$LON"
	need "      at rest: no invocation is pending or running for it, and every controller has nothing to do" "explain --id of the converged lonely"
	ctlneed instances "from the store: " "the converged lonely"
	ctlneed instances "its last decision: lonely/0: first placement on $NODE" "the converged lonely"
	ctlneed instances "cause: " "the converged lonely"
	ctlneed instances "; declaration revision 1." "the converged lonely"
	ctlneed instances "evaluated now, not applied: nothing to do: lonely/0 is placed on $NODE as generation 1" "the converged lonely"
	ctlneed outcomes "[update outcome lonely converged]" "the converged lonely"
	ctlneed outcomes "cause: " "the converged lonely"
	ctlneed outcomes "evaluated now, not applied: nothing to do: the outcome of revision 1.2 of lonely is converged" "the converged lonely"
	ctlneed diagnoses "from the store: it has made no decision about this object" "the converged lonely"
	say "5. lonely, converged on a node: $(say "$OUT" | grep '^      at rest' | sed 's/^ *//')"
	say "   controller:instances: $(ctl instances | grep 'from the store' | sed 's/^ *//' | cut -c1-150)"
	say "     $(ctl instances | grep 'cause: ' | sed 's/^ *//')"
	say "   controller:outcomes: $(ctl outcomes | grep 'from the store' | sed 's/^ *//' | cut -c1-150)"
	say "     $(ctl outcomes | grep 'cause: ' | sed 's/^ *//')"
	say "PASS 3.5"

	# 10. A decision held by damping. flappy is ready and not ready by turns, 0.4 s
	# each. Once its bucket is empty, the diagnoses controller waits for a due
	# time, the one `waits` lists, and this run's memory says a decision is held.
	printf '{"changes": [{"op": "put", "kind": "workload", "name": "flappy", "fields": {"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3600"], "ready_within": "1s", "ports": [{"port": 8080}]}}]}\n' >"$WORK/w3-flappy.json"
	at "$WORK/w3-flappy.json" demo >/dev/null
	nx 0 get workload flappy --tenant demo --field id
	FL=$OUT
	n=0
	while :; do
		nx 0 explain --id "$FL"
		E10=$OUT
		T10=$(ctl diagnoses | sed -n 's/.*evaluated now, not applied: waiting until \([0-9][0-9]*\) ms on the running clock, .*(the due time of diagnosis, entry form): flappy: .*once the damping bucket holds two.*/\1/p' | head -1)
		if [ -n "$T10" ] && has "this run's memory: a decision is held by damping: "; then
			nx 0 waits
			has "controller:diagnoses flappy $FL: due at $T10 ms on the running clock" && break
		fi
		n=$((n + 1))
		[ $n -gt 300 ] && fail "explain --id of flappy never showed a decision held by damping, with the due time waits lists: $E10"
		sleep 0.1
	done
	OUT=$E10
	ctlneed diagnoses "from the store: " "flappy, damped"
	ctlneed diagnoses "its last decision: flappy: " "flappy, damped"
	say "10. flappy, ready and not ready by turns: controller:diagnoses: $(ctl diagnoses | grep 'evaluated now' | head -1 | sed 's/^ *evaluated now, not applied: //')"
	say "   $(ctl diagnoses | grep 'held by damping' | sed 's/^ *//')"
	L10=$(ctl diagnoses | sed -n "s/.*this run's memory: its damping bucket holds \\([0-9.]*\\) of .*/\\1/p")
	[ -n "$L10" ] || fail "explain --id of flappy does not say what its damping bucket holds: $(ctl diagnoses)"
	say "   $(ctl diagnoses | grep 'its damping bucket holds' | sed 's/^ *//')"
	nx 0 delete workload flappy --tenant demo
	waitfor 30 retired get --id "$FL" --field state
	say "PASS 3.10"

	# 2. A backoff. crash exits on start. Once it waits 12 s or more for its next
	# restart, the node is stopped, so that nothing below changes by a report.
	# instances waits until instance.due_ms, with the time `waits` lists and the
	# failures in a row.
	at "$(w3 crash 1)" demo >/dev/null
	nx 0 get workload crash --tenant demo --field id
	CR=$OUT
	n=0
	while :; do
		nx 0 waits
		W=$(say "$OUT" | grep '^controller:instances crash ' | grep '(instance.due_ms, field)' | head -1)
		IN=$(say "$W" | sed -n 's/.*, in \([0-9][0-9]*\) ms .*/\1/p')
		[ "${IN:-0}" -ge 12000 ] && break
		n=$((n + 1))
		[ $n -gt 600 ] && fail "crash never waited 12 s or more for a restart: $OUT"
		sleep 0.1
	done
	DUE=$(say "$W" | sed -n 's/.*: due at \([0-9][0-9]*\) ms .*/\1/p')
	kill -STOP "$FPID"
	# The node's last reports go stale 1.5 s after it stops, and that invokes the
	# controllers that read them: the answers below are read after it.
	sleep 2
	nx 0 delete workload pg --tenant demo
	need "  retire workload pg $PG rev " "delete workload pg"
	nx 0 delete volume db --tenant demo
	need "db waits for workload pg $PG (retiring), through mounts[0].volume" "delete volume db"
	nx 0 explain --id "$CR"
	ctlneed instances "evaluated now, not applied: waiting until $DUE ms on the running clock, in " "crash, in backoff"
	ctlneed instances "(the due time of instance.due_ms, field form): crash/0: restart after backoff " "crash, in backoff"
	ctlneed instances "its last decision: crash/0: execution " "crash, in backoff"
	F2=$(ctl instances | sed -n 's/.*restart after backoff [^(]*(failures \([0-9][0-9]*\)).*/\1/p' | head -1)
	[ "${F2:-0}" -ge 4 ] || fail "instances does not say how many failures in a row crash has: $(ctl instances)"
	ctlneed instances "failures $F2, backoff " "crash, in backoff: its last decision, from the store"
	A2=$(answer | nodiag)
	D2=$(ctl diagnoses | grep 'evaluated now' | sed 's/^ *//')
	say "2. crash, in backoff: controller:instances: $(ctl instances | grep 'evaluated now' | sed 's/^ *evaluated now, not applied: //')"
	say "   waits lists the same due time: $W"
	say "PASS 3.2"

	# 3. A held retirement. pg mounts db and its node is stopped; both are deleted.
	# For db, retirement waits on the retiring pg, by identity. For pg, retirement
	# waits on its instance, and instances waits for the node to report the stop.
	nx 0 explain --id "$DB"
	need "      not at rest: " "explain --id of db"
	ctlneed retirement "evaluated now, not applied: waiting on workload pg $PG (retiring), through mounts[0].volume" "db, held"
	ctlneed retirement "No due time: the wait ends with a change to the existence and state of an object of any kind, a read it declared" "db, held"
	ctlneed instances "evaluated now, not applied: waiting for pg $PG (retiring) to be retired" "db, held"
	A3D=$(answer)
	say "3. db, deleted while the retiring pg mounts it: controller:retirement: $(ctl retirement | grep 'evaluated now' | head -1 | sed 's/^ *evaluated now, not applied: //')"
	nx 0 explain --id "$PG"
	ctlneed retirement "evaluated now, not applied: waiting on instance pg/0, placed on node $NODE, which has not reported it stopped" "pg, held"
	ctlneed retirement "No due time: the wait ends with a change to instance.state, a read it declared" "pg, held"
	ctlneed instances "evaluated now, not applied: waiting for node $NODE to report that execution 1 of pg/0 has stopped" "pg, held"
	ctlneed instances "No due time: the wait ends with a change to instance.execution, an observation it declared" "pg, held"
	ctlneed diagnoses "evaluated now, not applied: nothing to do: pg is retiring and has no open diagnosis" "pg, held"
	ctlneed outcomes "(the due time of outcome, entry form): pg: its delete fails if it is not retired within" "pg, held"
	A3P=$(answer)
	say "   pg, deleted with its node stopped: controller:retirement: $(ctl retirement | grep 'evaluated now' | sed 's/^ *evaluated now, not applied: //')"
	say "   controller:instances: $(ctl instances | grep 'evaluated now' | sed 's/^ *evaluated now, not applied: //')"
	say "PASS 3.3"

	# 4, second half. kill -9 and a start, the node still stopped, with a test
	# fault: the start invokes no controller for db, pg or crash. This run has
	# invoked nothing for them and remembers nothing of them, and the section
	# says so: no line of an invocation, no registered due time. The answers for
	# db and pg are the same but for the read point, so they come from the store
	# and each controller's function, not from what an invocation left behind.
	# So is crash's, but for diagnoses: it reads reports, this run has had none,
	# and its line says so.
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	export NEXTGEN_TEST_CONTROLLER_FAULT="runtime:drop-start:db,runtime:drop-start:pg,runtime:drop-start:crash"
	start "$D" --listen "$ADDR"
	unset NEXTGEN_TEST_CONTROLLER_FAULT
	# cold WHAT: the section in $OUT holds nothing an invocation of this run left.
	cold() {
		local i="$(inv instances)$(inv diagnoses)$(inv outcomes)$(inv retirement)"
		[ -z "$i" ] || fail "after a start that invokes nothing for $1, its section remembers an invocation ($i): $OUT"
		has "this run's memory: last invoked by" && fail "after a start that invokes nothing for $1, its section remembers an invocation: $OUT"
		has "this run's memory: the due time registered for it is" && fail "after a start that invokes nothing for $1, a due time is registered for it: $OUT"
		return 0
	}
	same 10 "$A3D" db "$DB"
	cold db
	same 10 "$A3P" pg "$PG"
	cold pg
	same 10 "$A2" crash "$CR" nodiag
	cold crash
	ctlneed instances "evaluated now, not applied: waiting until $DUE ms on the running clock, in " "crash, after the restart"
	ctlneed instances "this run's memory: no due time is registered for it" "crash, after a start that invoked nothing for it"
	# 11. Explain leaves the damping bucket alone: it evaluates with a copy. The
	# bucket of crash is this run's memory, built by the diagnoses controller's
	# first invocation for it, and this run has had none. After three explains it
	# is still not loaded. A build whose evaluation used the workload's own bucket
	# would have loaded it, and would spend from it at each explain that decides.
	for i in 1 2 3; do
		nx 0 explain --id "$CR"
		ctlneed diagnoses "this run's memory: its damping bucket is not loaded: this run has not invoked this controller for it" "crash, explain $i after a start that invoked nothing for it"
		has "its damping bucket holds" && fail "explain $i of crash loaded its damping bucket: the evaluation wrote the workload's own bucket: $(ctl diagnoses)"
	done
	E11=$(ctl diagnoses | grep 'its damping bucket' | sed 's/^ *//')
	I4=$(fig3 controller_invocations)
	[ "${I4:-0}" -ge 1 ] || fail "the start invoked no controller at all ($I4): the test fault held more than db, pg and crash"
	say "   kill -9 and a start that invokes no controller for db, pg or crash (a test fault), the node still stopped: explain --id of each reads the same,"
	say "   each controller's last decision and evaluated answer alike, with no line from this run's memory of an invocation or a registered due time,"
	say "   but for crash's diagnoses, which reads reports: before, $D2"
	say "   after, with no report in this run: $(ctl diagnoses | grep 'evaluated now' | sed 's/^ *//')"
	say "PASS 3.4"
	say "11. crash, explained three more times in that run: controller:diagnoses: $E11"
	say "PASS 3.11"
	stop

	# 6 and 9. The same store, with test faults: instances' invocations for b read
	# a field it did not declare; its first for c proposes a row of a kind it did
	# not declare; and the feed's read of the store fails for ever at the change
	# to a row named stuck. The node is still stopped, so nothing invokes
	# instances again for c before explain is read.
	export NEXTGEN_TEST_CONTROLLER_FAULT="instances:undeclared-read:b,instances:undeclared-write:c,runtime:fail-read:stuck:100000000"
	start "$D" --listen "$ADDR"
	unset NEXTGEN_TEST_CONTROLLER_FAULT
	nx 0 get workload b --tenant demo --field id
	BID=$OUT
	nx 0 get workload c --tenant demo --field id
	CID=$OUT
	n=0
	until nx 0 explain --id "$BID" && has "controller:instances failed"; do
		n=$((n + 1))
		[ $n -gt 100 ] && fail "explain --id of b does not show the failed invocation: $OUT"
		sleep 0.1
	done
	need "      not at rest: controller:instances failed" "explain --id of b"
	ctlneed instances "this run's memory: its last invocation failed at " "b, an undeclared read"
	ctlneed instances "error[C0101] controller:instances: the invocation for workload b read workload." "b, an undeclared read"
	ctlneed instances "It is not tried again until its next trigger" "b, an undeclared read"
	say "6. b, whose invocation read outside its declaration: $(say "$OUT" | grep '^      not at rest' | sed 's/^ *//')"
	say "   controller:instances: $(ctl instances | grep 'its last invocation failed' | sed 's/^ *//')"
	say "PASS 3.6"

	# A time limit on 9 of its own: its feed stands still, and a decision
	# proposed then waits for ever.
	limit3 120 "3.9"
	LIM9=$LIM

	# 9. What reached only the server's log before. A refused decision (D0108) is
	# in explain for the object it was about. A feed whose read of the store fails
	# is in explain for every object while it tries again; past 10 s, explain,
	# status and the audit scan say it is stopped, on which change, since when, and
	# with what error. A scan that ends without a verdict is counted in status.
	nx 0 explain --id "$CID"
	ctlneed instances "this run's memory: its last invocation failed at " "c, an undeclared write"
	ctlneed instances "its decision was refused: error[D0108]" "c, an undeclared write"
	ctlneed instances "controller:instances did not declare that it writes dns_record" "c, an undeclared write"
	say "9. c, whose decision admission refused: controller:instances: $(ctl instances | grep 'its last invocation failed' | sed 's/^ *//' | cut -c1-330)"
	kill -CONT "$FPID"
	waitfor 30 1 status --field sessions_open
	at "$(w3 stuck 1)" demo >/dev/null
	nx 0 get workload stuck --tenant demo --field id
	ST=$OUT
	n=0
	until nx 0 explain --id "$ST" && has "this run's memory: the change feed's read of the store has failed "; do
		n=$((n + 1))
		[ $n -gt 50 ] && fail "explain --id of stuck does not say the feed's read fails: $OUT"
		sleep 0.1
	done
	need "at the change at 1." "explain --id of stuck"
	need "to workload stuck ($ST), since " "explain --id of stuck"
	need "It tries again, and every later change waits behind it. The error: test fault: the feed's read of the store fails" "explain --id of stuck"
	need "      not at rest: " "explain --id of stuck"
	ctlneed instances "evaluated now, not applied: it would decide: stuck/0: first placement on $NODE" "stuck"
	ctlneed instances "this run's memory: no invocation is pending or running for it: the change feed stands still (above)" "stuck"
	say "   stuck, applied while the feed's read fails at its change: controller:instances: $(ctl instances | grep 'evaluated now' | sed 's/^ *evaluated now, not applied: //' | cut -c1-80)"
	say "   controller:instances: $(ctl instances | grep "this run's memory" | sed 's/^ *//')"
	say "   $(say "$OUT" | grep "^      this run's memory: the change feed" | sed 's/^ *//')"
	n=0
	until nx any status --field feed_stopped && [ "$CODE" = 0 ]; do
		n=$((n + 1))
		[ $n -gt 200 ] && fail "status has no feed_stopped 20 s after the feed's read began to fail: $OUT"
		sleep 0.1
	done
	need "the change feed is stopped on the change at 1." "status --field feed_stopped"
	need "to workload stuck ($ST), since " "status --field feed_stopped"
	need "No later change reaches a controller until that read succeeds" "status --field feed_stopped"
	need "The error: test fault: the feed's read of the store fails" "status --field feed_stopped"
	S9=$OUT
	n=0
	until grep -q "controllers: the change feed is stopped on the change at 1\." "$D.out"; do
		n=$((n + 1))
		[ $n -gt 50 ] && fail "the server's log has no line for the stopped feed"
		sleep 0.1
	done
	nx 0 explain --id "$LON"
	need "      this run's memory: the change feed is stopped on the change at 1." "explain --id of another object, lonely"
	need "      not at rest: " "explain --id of lonely while the feed is stopped"
	nx any audit
	[ "$CODE" != 0 ] || fail "the audit scan exited 0 with the feed stopped: $OUT"
	need "the audit scan did not run" "the audit scan with the feed stopped"
	need "the change feed is stopped on the change at 1." "the audit scan with the feed stopped"
	A9=$CODE
	[ "$(fig3 audit_scans_not_run)" = 1 ] || fail "status counts $(fig3 audit_scans_not_run) audit scans without a verdict, not 1"
	nx 0 status --field audit_scan_not_run_last
	need "the audit scan did not run" "status --field audit_scan_not_run_last"
	[ "$(fig3 audit_decisions)" = 0 ] || fail "status counts an audit decision"
	say "   status feed_stopped: $(say "$S9" | cut -c1-260)"
	say "   explain --id of another object says the same; nextgen audit exits $A9: the scan did not run; status audit_scans_not_run 1"
	kill -TERM "$LIM9" "$LIM3" 2>/dev/null
	wait "$LIM9" "$LIM3" 2>/dev/null
	say "PASS 3.9"
	kill -9 "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
	stop
	nested_reads
	say "7. stage 2's step 7 and stage 4's last step read explain: scripts/stage2.sh and scripts/stage4.sh, run on their own"
fi

if wants 4; then
	step "4. The damping rule: a controller that loops through the store is held to its decision budget"
	D=$WORK/s4
	"$BIN" token remove --file "$TOK" --node "$NODE" >/dev/null 2>&1
	TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
	[ -n "$TOKEN_node" ] || fail "token add --node $NODE printed no token"
	# w4 NAME V: write a changeset that puts workload NAME with env V; prints the file.
	w4() {
		local f="$WORK/w4-$1-$2.json"
		printf '{"changes": [{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37", "env": {"V": "%s"}}}]}\n' "$1" "$2" >"$f"
		say "$f"
	}
	fig4() { nx 0 status --field "$1"; say "$OUT"; }
	now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
	# ctl4 NAME: the lines of $OUT under "controller:NAME" in the controllers section.
	ctl4() { say "$OUT" | awk -v c="      controller:$1" '$0 == c { on = 1; next } /^      controller:/ { on = 0 } on'; }
	ctlneed4() {
		case $(ctl4 "$1") in *"$2"*) ;; *) fail "$3: controller:$1's lines lack \"$2\": $(ctl4 "$1")" ;; esac
	}
	# clock4: the running clock, in ms, at the read point of the explain in $OUT.
	clock4() { say "$OUT" | sed -n 's/.*the running clock read \([0-9][0-9]*\) ms\.$/\1/p'; }
	# cnt4: how many decisions the store holds by controller:instances about loop.
	cnt4() {
		nx 0 decisions --from 1.0 --target "$LOOP" --controller controller:instances --count
		say "$OUT"
	}
	# end4: the end of the hold in the explain in $OUT, and the ms left: "T LEFT", or nothing.
	end4() { ctl4 instances | sed -n 's/.*evaluated now, not applied: held by its decision budget until \([0-9][0-9]*\) ms on the running clock, in \([0-9][0-9]*\) ms .*/\1 \2/p'; }
	# hold4: explain loop until its instances controller holds a decision; T4 is the hold's
	# end on the running clock and L4 the ms left.
	hold4() {
		local n=100 e
		while :; do
			nx any explain --id "$LOOP"
			e=$(end4)
			T4=${e%% *}
			L4=${e##* }
			[ -n "$e" ] && return 0
			n=$((n - 1))
			[ $n -le 0 ] && fail "explain --id of loop names no decision held by the budget within 10 s: $OUT"
			sleep 0.1
		done
	}
	# fresh4: wait for a hold that has just begun, with all but 600 ms of one refill left.
	fresh4() {
		local n=300
		until hold4 && [ "$L4" -ge $((R4 - 600)) ]; do
			n=$((n - 1))
			[ $n -le 0 ] && fail "no hold of loop was read within 600 ms of its beginning"
		done
	}
	conv4() {
		case $(outcome "$1") in "converged at "*) return 0 ;; esac
		return 1
	}
	# converge4 FILE: apply FILE and wait for its outcome to converge; prints the ms it took.
	converge4() {
		local t0 cs n=300
		t0=$(now_ms)
		nx 0 apply -f "$1" --tenant demo
		cs=$(changeset)
		until conv4 "$cs"; do
			n=$((n - 1))
			[ $n -le 0 ] && fail "the outcome of $1 did not converge within 30 s: $(outcome "$cs")"
			sleep 0.1
		done
		say $(($(now_ms) - t0))
	}
	fake4() {
		mkdir -p "$1"
		NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$1" --script "page=listen:8080" --time-scale "$SCALE" >>"$1/log" 2>&1 &
		FPID=$!
	}
	# A time limit, as in step 3: past it the step's server is killed, so that a command
	# that waits on it returns, and the step fails.
	(
		sleep 240 &
		trap 'kill $! 2>/dev/null; exit 0' TERM
		wait $!
		kill -0 $$ 2>/dev/null || exit 0
		say "FAIL in step \"$STEP\": step 4 did not end within 240 s: a command it runs does not return, or a wait has no end. The server is killed so that it does" >&2
		pkill -9 -f "server --dir $D " 2>/dev/null
	) &
	LIM4=$!
	# The fault: an invocation of controller:instances for the workload named loop that
	# decided nothing proposes a decision that changes a row the controller reads. The
	# entry invokes it again: a controller that loops through the store.
	export NEXTGEN_TEST_CONTROLLER_FAULT="instances:loop:loop"
	start "$D"
	unset NEXTGEN_TEST_CONTROLLER_FAULT
	ADDR=$(cat "$D/nextgen.addr")
	at "$X/tenant.json" root >/dev/null
	fake4 "$WORK/f4"
	# The budget, from the declaration: B in hand and one more every R, R scaled as the
	# server's other running-clock durations are.
	nx 0 controllers
	set -- $(say "$OUT" | sed -n 's/^[0-9]* controller:instances: .*, budget \([0-9][0-9]*\) decisions for one object and one more every \([0-9][0-9]*\) ms$/\1 \2/p')
	B4=${1:-}
	R4=$((${2:-0} / SCALE))
	[ "$B4" = 20 ] && [ "$R4" = 3000 ] || fail "the instances controller's budget is not 20 decisions and one more every 30000 ms (3000 ms at time scale $SCALE): $B4, $R4"
	# Another workload, before the loop: the time from an apply that needs a new generation
	# to its convergence.
	converge4 "$(w4 calm 1)" >/dev/null
	MS_BEFORE=$(converge4 "$(w4 calm 2)")
	nx 0 get workload calm --tenant demo --field id
	CALM=$OUT

	# 1. The loop. The store holds at most B + T/R of the controller's decisions about loop,
	# T being the running time since just before loop was applied. And it holds more than B:
	# the loop goes on at one decision every R, it is not stopped.
	nx 0 explain --id "$CALM"
	C0=$(clock4)
	at "$(w4 loop 1)" demo >/dev/null
	nx 0 get workload loop --tenant demo --field id
	LOOP=$OUT
	sleep 10
	N1=$(cnt4)
	nx 0 explain --id "$LOOP"
	C1=$(clock4)
	[ -n "$C0" ] && [ -n "$C1" ] || fail "explain printed no running clock: $OUT"
	MAX1=$((B4 + (C1 - C0) / R4))
	[ "$N1" -le "$MAX1" ] || fail "the store holds $N1 decisions of controller:instances about loop after $((C1 - C0)) ms of running time: more than $B4 + $((C1 - C0)) / $R4 = $MAX1"
	[ "$N1" -ge $((B4 + 2)) ] || fail "the store holds $N1 decisions of controller:instances about loop after $((C1 - C0)) ms: the loop did not run, or it was stopped and not held to one decision every $R4 ms"
	say "1. controller:instances loops on workload loop (a test fault): after $((C1 - C0)) ms of running time the store holds $N1 of its decisions about loop; the bound is $B4 + $((C1 - C0)) / $R4 = $MAX1"
	say "PASS 4.1"

	# 2. What a person sees. status counts one object held, for that controller alone.
	# explain prints the hold, its end and the reason of the decision held, evaluated from
	# the store, and the same hold from this run's memory, marked. waits lists the due
	# time. The log has C0103 once, though the hold has ended and begun again at each
	# decision since.
	waitfor 5 1 status --field held_instances
	for c in diagnoses outcomes retirement; do
		[ "$(fig4 held_$c)" = 0 ] || fail "status counts $(fig4 held_$c) objects held for controller:$c"
	done
	[ "$(fig4 decision_holds_begun)" = 1 ] || fail "status counts $(fig4 decision_holds_begun) holds begun, not 1"
	n=0
	while :; do
		hold4
		E2=$OUT
		nx 0 view workload loop --tenant demo
		V2=$(say "$OUT" | grep "^  held ")
		nx 0 waits
		case $V2 in *"held by controller:instances' decision budget until $T4 ms on the running clock, in "*)
			has "controller:instances loop $LOOP: due at $T4 ms on the running clock, in " && break
			;;
		esac
		n=$((n + 1))
		[ $n -ge 10 ] && fail "waits or view workload does not name the hold explain names for loop ($T4 ms): view: $V2; waits: $OUT"
	done
	case $V2 in *": test fault: loop/0: a decision that invokes this controller again"*) ;; *) fail "view workload does not give the reason of the decision held: $V2" ;; esac
	need "(controller.budget, entry): held by its decision budget: test fault: loop/0" "waits"
	W2=$(say "$OUT" | grep "^controller:instances loop ")
	OUT=$E2
	need "      not at rest: controller:instances has a decision held by its decision budget" "explain --id of loop"
	ctlneed4 instances "evaluated now, not applied: held by its decision budget until $T4 ms on the running clock, in " "loop"
	ctlneed4 instances "(the due time of controller.budget, entry form): its $B4 newest decisions about the object were made from " "loop"
	ctlneed4 instances "and its budget is $B4 decisions in hand and one more every $R4 ms. The decision held: test fault: loop/0: a decision that invokes this controller again" "loop"
	ctlneed4 instances "this run's memory: a decision is held by its decision budget, since " "loop"
	ctlneed4 instances "this run's memory: the due time registered for it is $T4 ms on the running clock (controller.budget, entry form)" "loop"
	ctlneed4 instances "cause: the due time of controller.budget (entry), " "loop: the cause of its last decision"
	# The listing says which budgets are enforced: the six controllers on the runtime. The
	# three others declare one and are marked. (Five were marked before slice 5 moved the
	# secrets and sign-in controllers onto the runtime.)
	nx 0 controllers
	N2=$(say "$OUT" | grep -c "ms, declared and not enforced: it does not run on the runtime$")
	[ "$N2" = 3 ] || fail "controllers marks $N2 budgets as declared and not enforced, not 3: $OUT"
	say "$OUT" | grep -q "controller:instances: runs runtime, .* ms$" || fail "controllers marks the instances controller's budget, which is enforced: $OUT"
	L2=$(grep -c 'warning\[C0103\] controller:instances: a decision about loop ' "$D.out")
	[ "$L2" = 1 ] || fail "the server's log has C0103 for loop $L2 times, not once: $(grep 'C0103' "$D.out")"
	say "2. status: held_instances 1, decision_holds_begun 1. explain --id of loop:"
	say "   $(say "$E2" | grep '^      not at rest' | sed 's/^ *//')"
	ctl4 instances | grep -E "held by its decision budget|the due time registered" | sed 's/^ */   /' | cut -c1-420
	say "   waits: $(say "$W2" | cut -c1-200)"
	say "   view workload: $(say "$V2" | sed 's/^ *//' | cut -c1-200)"
	say "   the log, once: $(grep 'warning\[C0103\]' "$D.out" | cut -c14-260)"
	say "PASS 4.2"

	# 6. Explain's evaluation does not spend the budget. Twelve explains of loop inside one
	# hold leave the count of decisions and the hold's end as they were. A decision the
	# loop makes between them ends the try: it is made again from a hold that has just begun.
	n=0
	while :; do
		fresh4
		N6=$(cnt4)
		T6=$T4
		ok=1
		for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
			nx 0 explain --id "$LOOP"
			e=$(end4)
			[ "${e%% *}" = "$T6" ] || ok=0
		done
		M6=$(cnt4)
		[ $ok = 1 ] && [ "$M6" = "$N6" ] && break
		n=$((n + 1))
		[ $n -ge 6 ] && fail "in 6 tries, twelve explains of loop never left its count of decisions and its hold's end unchanged: count $N6 then $M6, end $T6 ms then ${e%% *} ms"
	done
	say "6. twelve explains of loop inside one hold: its decisions stay $N6 and the hold's end stays $T6 ms"
	say "PASS 4.6"

	# 3. Another workload is changed during the loop. Its restart decision comes, and it
	# converges.
	MS_DURING=$(converge4 "$(w4 calm 3)")
	nx 0 decisions --from 1.0 --target "$CALM" --controller controller:instances
	need "calm/0: revision 1.3 needs a new generation; restart as generation 3" "the decisions about calm"
	# Its cause is its own change. Had loop's hold held calm too, the restart would have been
	# made at a due time of the budget.
	nx 0 decisions --from 1.0 --target "$CALM" --controller controller:instances --cause
	C3=$(say "$OUT" | grep -A1 "calm/0: revision 1.3 needs a new generation" | tail -1)
	case $C3 in *"cause: a change at "*" to workload calm "*) ;; *) fail "calm's restart during the loop was not caused by its own change: $C3" ;; esac
	[ "$(fig4 held_instances)" = 1 ] || fail "status counts $(fig4 held_instances) objects held for controller:instances, not 1: calm is held too, or loop is not"
	say "3. calm, changed during the loop: restarted as generation 3 and converged $MS_DURING ms after its apply; before the loop the same change took $MS_BEFORE ms"
	say "   its restart's $(say "$C3" | sed 's/^ *//' | cut -c1-110)"
	say "PASS 4.3"

	# 4. kill -9 and a start, the fault still on. The hold is computed from the stored
	# decisions: its end is the same number of ms on the running clock, and no burst
	# follows. Over 5 s the count grows by at most 2: two decisions one refill apart fit in
	# 5 s, where a new burst would be 20.
	fresh4
	N4=$(cnt4)
	T=$T4
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	export NEXTGEN_TEST_CONTROLLER_FAULT="instances:loop:loop"
	start "$D" --listen "$ADDR"
	unset NEXTGEN_TEST_CONTROLLER_FAULT
	NA=$(cnt4)
	hold4
	N5=$(cnt4)
	if [ "$NA" = "$N4" ] && [ "$N5" = "$N4" ]; then
		[ "$T4" = "$T" ] || fail "after kill -9 and a start, with no decision between, loop's hold ends at $T4 ms and not at $T ms as before"
		say "4. kill -9 and a start: loop's hold ends at $T4 ms on the running clock, as before the kill, with its decisions still $N5"
	else
		[ "$N5" = $((N4 + 1)) ] || fail "after kill -9 and a start the count of loop's decisions went from $N4 to $N5: more than the one the hold's end allows"
		[ "$T4" = "$T" ] || [ "$T4" -ge $((T + R4)) ] || fail "after kill -9 and a start loop's hold ends at $T4 ms; before, at $T ms, and one decision was made since"
		say "4. kill -9 and a start: the held decision was made at the hold's end, while the first reads ran; the hold read then ends at $T4 ms (before the kill: $T ms)"
	fi
	waitfor 5 1 status --field held_instances
	sleep 5
	N6=$(cnt4)
	[ $((N6 - N5)) -le 2 ] || fail "a burst after the restart: loop's decisions grew from $N5 to $N6 in 5 s; at most 2 fit at one every $R4 ms"
	L4N=$(grep -c 'warning\[C0103\] controller:instances: a decision about loop ' "$D.out")
	[ "$L4N" = 2 ] || fail "the server's log has C0103 for loop $L4N times, not twice: once in each run of the control plane"
	say "   over the next 5 s its decisions grew from $N5 to $N6, at most 2; the log has C0103 once more, for this run"
	say "PASS 4.4"

	# 5. A held decision is made once, from current state. Two revisions of loop are
	# applied inside one hold: the restart each needs is held, and explain names the
	# second. Then kill -9 and a start without the fault. The hold is still there, from
	# the store. At its end one decision is made: a restart for revision 1.3, with the
	# budget's due time as its cause. Revision 1.2 was never started: skipped, not queued.
	# Then loop is at rest.
	fresh4
	nx 0 apply -f "$(w4 loop 2)" --tenant demo
	nx 0 apply -f "$(w4 loop 3)" --tenant demo
	heldrev4() {
		nx 0 explain --id "$LOOP"
		case $(ctl4 instances) in *"The decision held: loop/0: revision 1.3 needs a new generation; restart as generation 2"*) return 0 ;; esac
		return 1
	}
	n=0
	until heldrev4; do
		n=$((n + 1))
		[ $n -ge 20 ] && fail "explain --id of loop does not name the held restart for revision 1.3: $(ctl4 instances)"
		sleep 0.05
	done
	H5=$(ctl4 instances | grep 'evaluated now, not applied: held by' | sed 's/^ *//')
	N7=$(cnt4)
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	start "$D" --listen "$ADDR"
	nx any explain --id "$LOOP"
	A5=$(end4)
	waitfor 15 2 view workload loop --tenant demo --field instance.generation
	nx 0 decisions --from 1.0 --target "$LOOP" --controller controller:instances --cause
	D5=$(say "$OUT" | tail -2)
	case $D5 in *"loop/0: revision 1.3 needs a new generation; restart as generation 2"*) ;; *) fail "the last decision of controller:instances about loop is not the restart for revision 1.3: $D5" ;; esac
	case $D5 in *"cause: the due time of controller.budget (entry), "*) ;; *) fail "the restart for revision 1.3 was not made at the end of the hold: its cause is not the budget's due time. On a machine so busy that the start took longer than the hold had left, this is a rerun: $D5" ;; esac
	has "revision 1.2 needs a new generation" && fail "a restart for revision 1.2 was made: the held decision was queued, not made from current state: $OUT"
	N8=$(cnt4)
	[ "$N8" = $((N7 + 1)) ] || fail "after the hold, controller:instances made $((N8 - N7)) decisions about loop, not 1"
	n=0
	until nx 0 explain --id "$LOOP" && has "      at rest: no invocation is pending or running for it, and every controller has nothing to do"; do
		n=$((n + 1))
		[ $n -ge 200 ] && fail "explain --id of loop does not print it as at rest within 20 s of the restart: $OUT"
		sleep 0.1
	done
	has "held by" && fail "explain --id of loop at rest still names a hold: $OUT"
	[ "$(cnt4)" = "$N8" ] || fail "controller:instances made more decisions about loop once it was at rest: $N8 then $(cnt4)"
	[ "$(fig4 held_instances)" = 0 ] || fail "status counts $(fig4 held_instances) objects held for controller:instances with the loop over"
	nx 0 audit
	has "error[" && fail "the audit scan made a decision: $OUT"
	say "5. two revisions of loop inside one hold; explain: $(say "$H5" | sed 's/.*The decision held: /the decision held: /' | cut -c1-150)"
	[ -n "$A5" ] && say "   kill -9 and a start without the fault: the first explain still reads the hold, until ${A5%% *} ms"
	say "   then one decision: $(say "$D5" | head -1 | cut -c1-150)"
	say "   $(say "$D5" | tail -1 | sed 's/^ *//' | cut -c1-120)"
	say "   no restart for revision 1.2; loop is at rest, with $N8 decisions; the audit scan decides nothing"
	say "PASS 4.5"

	# 7. A stop is never held. loop is brought to its budget again: one revision is
	# restarted at once, and the restart the next one needs is held. view workload says so.
	# The server is killed and started inside the hold, and loop is deleted. The node stops
	# the execution and reports it once. The decision that records the stop is made on that
	# report, not at the hold's end: held, it would be lost with the next restart, because
	# the node drops an execution it has reported stopped. loop is retired before the hold
	# would have ended. The start has the test fault that sub-step 8 needs.
	nx 0 apply -f "$(w4 loop 4)" --tenant demo
	waitfor 15 3 view workload loop --tenant demo --field instance.generation
	nx 0 apply -f "$(w4 loop 5)" --tenant demo
	hold4
	nx 0 view workload loop --tenant demo
	need "  held      held by controller:instances' decision budget until $T4 ms on the running clock, in " "view workload loop"
	need ": loop/0: revision 1.5 needs a new generation; restart as generation 4" "view workload loop"
	V7=$(say "$OUT" | grep "^  held " | sed 's/^ *//')
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	export NEXTGEN_TEST_CONTROLLER_FAULT="instances:drop-changes:calm"
	start "$D" --listen "$ADDR"
	unset NEXTGEN_TEST_CONTROLLER_FAULT
	hold4
	T7=$T4
	L7=$L4
	nx 0 delete workload loop --tenant demo
	n=150
	until [ "$(state "$LOOP")" = retired ]; do
		n=$((n - 1))
		[ $n -le 0 ] && fail "loop is $(state "$LOOP") 15 s after its delete"
		sleep 0.1
	done
	nx 0 explain --id "$CALM"
	C7=$(clock4)
	nx 0 decisions --from 1.0 --target "$LOOP" --controller controller:instances --cause
	D7=$(say "$OUT" | grep -A1 "loop/0: stopped; execution 3 ")
	[ -n "$D7" ] || fail "controller:instances made no decision that records the stop of loop's execution 3: $(say "$OUT" | tail -4)"
	case $D7 in *"the due time of controller.budget"*) fail "the stop of loop's execution was held and made at the hold's end: $D7" ;; esac
	has "revision 1.5 needs a new generation" && fail "the held restart for revision 1.5 was made though loop was deleted: $OUT"
	[ -n "$C7" ] && [ "$C7" -lt "$T7" ] || fail "loop was retired at $C7 ms on the running clock, not before the hold's end at $T7 ms: the stop waited for the hold, or the node took longer to stop than the $L7 ms the hold had left. On a machine that busy this is a rerun"
	say "7. loop at its budget again; view workload: $(say "$V7" | cut -c1-150)"
	say "   kill -9 and a start inside the hold, $L7 ms of it left; loop is deleted: its stop is decided on the node's report, and it is retired at $C7 ms, before the hold's end at $T7 ms"
	say "   $(say "$D7" | tail -1 | sed 's/^ *//' | cut -c1-120)"
	say "PASS 4.7"

	# 8. Explain proposes nothing when no budget holds the decision either. The server runs
	# with a test fault that drops the instances controller's change triggers for calm, so
	# the restart calm's next revision needs stays undecided: explain says the controller
	# would decide it, and after twelve explains the store holds no new decision of that
	# controller about calm. The audit scan then finds the missed trigger and makes the
	# decision, once: it was there to make.
	cq4() {
		nx 0 decisions --from 1.0 --target "$CALM" --controller controller:instances --count
		say "$OUT"
	}
	waitfor 15 3 view workload calm --tenant demo --field instance.generation
	N8=$(cq4)
	at "$(w4 calm 4)" demo >/dev/null
	for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
		nx 0 explain --id "$CALM"
		ctlneed4 instances "evaluated now, not applied: it would decide: calm/0: revision 1.4 needs a new generation; restart as generation 4 on $NODE" "calm, explain $i"
	done
	[ "$(cq4)" = "$N8" ] || fail "after twelve explains of calm the store holds $(cq4) decisions of controller:instances about it, not $N8: explain proposed what it evaluated"
	nx 0 view workload calm --tenant demo --field instance.generation
	[ "$OUT" = 3 ] || fail "calm is at generation $OUT after twelve explains, not 3"
	nx any audit
	need "error[C0102] controller:instances decided for calm" "the audit scan"
	waitfor 15 4 view workload calm --tenant demo --field instance.generation
	[ "$(cq4)" = $((N8 + 1)) ] || fail "the audit scan made $(($(cq4) - N8)) decisions of controller:instances about calm, not 1"
	say "8. calm's restart for revision 1.4 stays undecided (a test fault drops its triggers): twelve explains say the controller would decide it, and its decisions about calm stay $N8"
	say "   the audit scan then makes it, once"
	say "PASS 4.8"
	kill -TERM "$LIM4" 2>/dev/null
	wait "$LIM4" 2>/dev/null
	kill -9 "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
	stop
	nested_reads
fi

if wants 5; then
	step "5. Two timed loops on the runtime: secrets and sign-in as step records"
	D=$WORK/s5
	P5=4 # seconds: the test setting for both checks' periods and for the first backoff
	S5A="not-a-real-value-$RANDOM$RANDOM"
	S5B="not-a-second-value-$RANDOM$RANDOM"
	S5C="not-a-client-secret-$RANDOM$RANDOM"
	fig5() { nx 0 status --field "$1"; say "$OUT"; }
	now5() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
	# ctl5 NAME: the lines of $OUT under "controller:NAME" in explain's controllers section.
	ctl5() { say "$OUT" | awk -v c="      controller:$1" '$0 == c { on = 1; next } /^      controller:/ { on = 0 } on'; }
	ctlneed5() {
		case $(ctl5 "$1") in *"$2"*) ;; *) fail "$3: controller:$1's lines lack \"$2\": $(ctl5 "$1")" ;; esac
	}
	ctllacks5() {
		case $(ctl5 "$1") in *"$2"*) fail "$3: controller:$1's lines have \"$2\": $(ctl5 "$1")" ;; esac
	}
	# due5 CONTROLLER ID: the due time `waits` lists for the pair, in ms, or nothing.
	due5() {
		nx 0 waits
		say "$OUT" | sed -n "s/^controller:$1 [^ ]* $2: due at \([0-9][0-9]*\) ms on the running clock, .*/\1/p"
	}
	# poll5 SECONDS WHAT TEST...: run TEST every 100 ms until it succeeds.
	poll5() {
		local n=$(($1 * 10)) what=$2
		shift 2
		until "$@"; do
			n=$((n - 1))
			[ $n -le 0 ] && fail "$what: not within the time. The last output: $OUT"
			sleep 0.1
		done
	}
	# meta5 FIELD: a field of the provider's step record.
	meta5() { nx 0 get provider_metadata home --tenant root --field "$1"; say "$OUT"; }
	failures5() { nx any get provider_metadata home --tenant root --field failures && [ "$CODE" = 0 ] && [ "$OUT" = "$1" ]; }
	# sdec5 / pdec5: the decisions about the secret db, and controller:sign-in's about the
	# provider, each with its cause on the line after it.
	sdec5() { nx 0 decisions --from 1.0 --target "$SID5" --cause; }
	pdec5() { nx 0 decisions --from 1.0 --target "$PID5" --controller controller:sign-in --cause; }
	pcount5() { nx 0 decisions --from 1.0 --target "$PID5" --controller controller:sign-in --count; say "$OUT"; }
	opened5() { sdec5 && has "$1"; }
	# idp5 ROTATIONS HOURS: a changeset that puts identity provider home; prints the file.
	idp5() {
		local f="$WORK/s5-idp-$1-$2.json"
		perl -e 'local $/; open my $h, "<", $ARGV[0] or die; my $ca = <$h>; $ca =~ s/\n/\\n/g;
			printf "{\"changes\": [{\"op\": \"put\", \"kind\": \"identity_provider\", \"name\": \"home\", \"fields\": {\"issuer\": \"%s\", \"client_id\": \"nextgen-test\", \"client_secret\": \"oidc\", \"ca\": \"%s\", \"key_rotations\": %d, \"signed_in_for\": \"%dh\"}}]}\n", $ARGV[1], $ca, $ARGV[2], $ARGV[3]' \
			"$WORK/s5.root.pem" "$ISS5" "$1" "$2" >"$f" || fail "perl could not write $f"
		say "$f"
	}
	# A time limit, as in steps 3 and 4: past it the step's server is killed, so that a
	# command that waits on it returns, and the step fails.
	(
		sleep 240 &
		trap 'kill $! 2>/dev/null; exit 0' TERM
		wait $!
		kill -0 $$ 2>/dev/null || exit 0
		say "FAIL in step \"$STEP\": step 5 did not end within 240 s: a command it runs does not return, or a wait has no end. The server is killed so that it does" >&2
		pkill -9 -f "server --dir $D " 2>/dev/null
	) &
	LIM5=$!
	# The test settings: both outside checks every P5 seconds (10 min without them), the
	# first backoff P5 seconds (1 min), an issuer on loopback, and a file of secret versions
	# whose values a check of the provider removes first. The file provider holds its file
	# in memory, so a running server sees no change made to the file itself.
	export NEXTGEN_SECRETS_PERIOD=${P5}s NEXTGEN_SIGNIN_REFRESH=${P5}s NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1
	export NEXTGEN_TEST_SECRET_REMOVE=$WORK/s5.remove
	start "$D"
	at "$X/tenant.json" root >/dev/null
	nx 0 secret set db --tenant demo < <(printf '%s' "$S5A")
	nx 0 get secret db --tenant demo --field id
	SID5=$OUT

	# 1. A secret at rest. Its controller waits for a due time of the third form: the
	# running time of the secret's last entry plus whole periods. The provider is asked at
	# the secret's change and at each due time, and by nothing else: six explains and an
	# audit scan between two due times leave the figure where it was. The next due time is
	# the one before plus one period, to the millisecond.
	# A build that fails: one whose evaluation for explain or whose audit scan asks the
	# provider (the first return of reconcileSecret's check removed) raises secret_checks by
	# seven; one that counts the period from the invocation's own time drifts off T + period.
	poll5 10 "the secrets controller registered no due time for db" eval '[ -n "$(due5 secrets "$SID5")" ]'
	for try in 1 2 3; do
		T5=$(due5 secrets "$SID5")
		C5=$(fig5 secret_checks)
		for i in 1 2 3 4 5 6; do
			nx 0 explain --id "$SID5"
		done
		E5=$OUT
		nx 0 audit
		A5=$OUT
		C5B=$(fig5 secret_checks)
		[ "$(due5 secrets "$SID5")" = "$T5" ] && break
		[ "$try" = 3 ] && fail "three times a due time of db passed while six explains and an audit ran"
	done
	OUT=$E5
	ctlneed5 secrets "from the store: it has made no decision about this object" "db at rest"
	ctlneed5 secrets "evaluated now, not applied: waiting until $T5 ms on the running clock, in " "db at rest"
	ctlneed5 secrets "(the due time of secret, period form): secret db: the secret provider is asked whether it holds each version the store names, every ${P5}s from the secret's last entry" "db at rest"
	ctllacks5 secrets "R0501" "db at rest"
	OUT=$A5
	need "controller:secrets: 1 objects scanned, 0 decisions" "the audit scan"
	[ "$C5B" = "$C5" ] || fail "six explains and an audit scan of db between two due times raised secret_checks from $C5 to $C5B: one of them asked the provider"
	poll5 10 "db's due time $T5 did not pass" eval '[ "$(due5 secrets "$SID5")" != "$T5" ]'
	T5B=$(due5 secrets "$SID5")
	[ "$T5B" = $((T5 + P5 * 1000)) ] || fail "db's due time after $T5 ms is $T5B ms, not $((T5 + P5 * 1000)): the period is not counted from the secret's last entry"
	[ "$(fig5 secret_checks)" = $((C5 + 1)) ] || fail "secret_checks is $(fig5 secret_checks) after one due time, not $((C5 + 1))"
	say "1. secret db at rest: its controller waits until $T5 ms on the running clock, a due time on a period of $P5 s from the secret's last entry"
	say "   six explains and an audit scan before it: secret_checks stays $C5. At the due time it is $((C5 + 1)), nothing is written, and the next due time is $T5B ms"
	say "PASS 5.1"

	# 2. A version's value is removed from the provider by hand. R0501 opens at the next
	# check, and the decision's cause is that due time.
	# A build that fails: one that checks on a ticker of its own gives the decision no
	# due-time cause; one that asks the provider only when the secret changes opens nothing.
	T5=$(due5 secrets "$SID5")
	say "db 1" >"$NEXTGEN_TEST_SECRET_REMOVE"
	poll5 15 "R0501 did not open on db" opened5 "opens error[R0501] secret db in root/demo: the secret provider holds no value for version 1, which the store names"
	C5=$(say "$OUT" | sed -n 's/^    cause: the due time of secret (period), \([0-9][0-9]*\) ms on the running clock; .*/\1/p' | tail -1)
	[ -n "$C5" ] || fail "the decision that opened R0501 has no due time of secret (period) as its cause: $OUT"
	[ "$C5" = "$T5" ] || [ "$C5" = $((T5 + P5 * 1000)) ] || fail "R0501's cause is the due time $C5 ms, not $T5 ms, which was registered when the value was removed, or the one after"
	need "[insert diagnosis db-v1 R0501 open]" "the decision that opened R0501"
	say "$OUT" | cut -c1-240 | sed 's/^/    /'
	nx 0 explain --id "$SID5"
	ctlneed5 secrets "its last decision: opens error[R0501] secret db in root/demo" "db with R0501 open"
	ctlneed5 secrets "cause: the due time of secret (period), $C5 ms on the running clock" "db with R0501 open"
	ctlneed5 secrets "evaluated now, not applied: waiting until " "db with R0501 open"
	ctlneed5 secrets "R0501 is open for version 1, and ends once the provider holds it or the secret is set again" "db with R0501 open"
	say "2. version 1's value removed from the provider: R0501 opened at the check due at $C5 ms, and that due time is the decision's cause"
	say "PASS 5.2"

	# 3. `secret set` ends R0501 at once: the cause is the secret's change, not a due time.
	# A build that fails: one that asks the provider only at a due time ends R0501 up to a
	# period later, with the due time as the cause.
	t0=$(now5)
	nx 0 secret set db --tenant demo < <(printf '%s' "$S5B")
	nx 0 get --id "$SID5" --field index
	I5=$OUT
	poll5 10 "R0501 did not end on db" opened5 "R0501 ends [update diagnosis db-v1 R0501 ended ready]"
	t1=$(now5)
	say "$OUT" | tail -1 | grep -qF "    cause: a change at $I5 to secret db ($SID5);" || fail "the decision that ended R0501 is not caused by the secret's change at $I5: $(say "$OUT" | tail -2)"
	nx 0 explain --id "$SID5"
	ctlneed5 secrets "its last decision: the provider holds the secret's value again, or a newer version; R0501 ends" "db after secret set"
	ctllacks5 secrets "R0501 is open" "db after secret set"
	say "3. secret set: R0501 ended within $((t1 - t0)) ms (the period is $P5 s), caused by the change at $I5"
	say "PASS 5.3"

	# 4. Sign-in. The test provider is down: it closes every connection. R0601 opens, and the
	# failure is in the store: the provider_metadata record is the job's step record, with no
	# issuer, since nothing was read yet.
	# A build that fails: one that keeps the failures in a row and the next attempt in memory
	# (the timed loop this replaces) writes no provider_metadata until a read passes, and get
	# finds none.
	PORT5=$(perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => 0) or die; print $s->sockport')
	[ -n "$PORT5" ] || fail "no free loopback port for the test provider"
	ISS5="https://127.0.0.1:$PORT5"
	printf '%s' "$S5C" >"$WORK/s5.client-secret"
	: >"$WORK/s5.down"
	"$BIN" debug oidc-provider --listen "127.0.0.1:$PORT5" --issuer "$ISS5" --client-id nextgen-test --client-secret-file "$WORK/s5.client-secret" \
		--redirect-uri "https://sign-in.d.example.com/.nextgen/sign-in/callback" --ca-out "$WORK/s5.root.pem" --down-file "$WORK/s5.down" >"$WORK/s5.provider.log" 2>&1 &
	FPID=$! # the script's cleanup kills it
	poll5 10 "the test provider wrote no root" test -s "$WORK/s5.root.pem"
	poll5 10 "the test provider does not listen" grep -q listening "$WORK/s5.provider.log"
	rm -f "$WORK/s5.client-secret"
	nx 0 secret set oidc --tenant root < <(printf '%s' "$S5C")
	at "$(idp5 0 12)" root >/dev/null
	nx 0 get identity_provider home --tenant root --field id
	PID5=$OUT
	DOC5="$ISS5/.well-known/openid-configuration"
	poll5 15 "no failed read of the provider was recorded" failures5 1
	# The record is read whole in one command; a second failure may land in between.
	for try in 1 2 3; do
		nx 0 get provider_metadata home --tenant root
		M5=$OUT
		F5=$(meta5 failures)
		D5=$(meta5 due_ms)
		nx 0 explain --id "$PID5"
		E5=$OUT
		[ "$(meta5 due_ms)" = "$D5" ] && break
	done
	OUT=$M5
	need "     2 issuer       \"\"" "get provider_metadata while the provider is down"
	need "    15 failures     $F5" "get provider_metadata while the provider is down"
	need "    16 last_error   \"R0601: the provider could not be reached over verified TLS; the control plane's log says why\"" "get provider_metadata while the provider is down"
	need "    17 due_ms       $D5" "get provider_metadata while the provider is down"
	need "    18 waiting_on   \"the next read of $DOC5, due at $D5 ms on the running clock, " "get provider_metadata while the provider is down"
	[ "$D5" -gt 0 ] || fail "the record's due_ms is $D5"
	say "$M5" | sed -n '/attempt_rev/,$p' | cut -c1-260 | sed 's/^/    /'
	OUT=$E5
	ctlneed5 sign-in "evaluated now, not applied: waiting until $D5 ms on the running clock, in " "the provider in backoff"
	ctlneed5 sign-in "(the due time of provider_metadata.due_ms, field form): identity provider home: $DOC5 is read again after $F5 failed attempts in a row; the last error: R0601: the provider could not be reached over verified TLS" "the provider in backoff"
	nx 0 decisions --from 1.0 --target "$PID5" --kind diagnosis
	need "R0601 open" "the provider's diagnosis"
	pdec5
	need "signed-in routes on its gateways answer 503 until this passes; failure 1 in a row, read again in ${P5}s [insert provider_metadata home failed attempts 1 due_ms " "the first failed read"
	say "4. the provider is down: R0601 is open, and provider_metadata home holds $F5 failed attempts in a row, the last error, the next attempt's due time ($D5 ms) and what it waits for; it has no issuer"
	say "PASS 5.4"

	# 5. The server is killed with kill -9 during the backoff and started. The failures in
	# a row go on from where they were, and the next read comes at the stored due time, not
	# at the start: the due time is a field of the record, on the running clock, which
	# starts again at the last entry's time. So the wait in wall time is never shorter than
	# the backoff.
	# A build that fails: one whose backoff lives in memory reads the issuer when it starts
	# (issuer_reads 1 at once) and counts the next failure as the first again.
	poll5 15 "no second failed read was recorded" failures5 2
	t2=$(now5)
	D5=$(meta5 due_ms)
	kill -9 "$PID"
	wait "$PID" 2>/dev/null
	PID=""
	start "$D"
	[ "$(meta5 failures)" = 2 ] || fail "after the restart the record holds $(meta5 failures) failures in a row, not 2"
	[ "$(meta5 due_ms)" = "$D5" ] || fail "after the restart the record's due_ms is $(meta5 due_ms), not $D5"
	poll5 10 "after the restart no due time is registered for the provider" eval '[ -n "$(due5 sign-in "$PID5")" ]'
	[ "$(due5 sign-in "$PID5")" = "$D5" ] || fail "after the restart the provider's registered due time is $(due5 sign-in "$PID5") ms, not the stored $D5 ms"
	nx 0 waits
	say "$OUT" | grep -qF "controller:sign-in home $PID5: due at $D5 ms on the running clock, " || fail "waits after the restart does not list the provider's stored due time: $OUT"
	say "$OUT" | grep -F "controller:sign-in home $PID5" | grep -qF "(provider_metadata.due_ms, field)" || fail "the provider's due time after the restart is not the record's field: $OUT"
	nx 0 explain --id "$PID5"
	K5=$(say "$OUT" | sed -n 's/.*the running clock read \([0-9][0-9]*\) ms\.$/\1/p')
	ctlneed5 sign-in "evaluated now, not applied: waiting until $D5 ms on the running clock, in " "the provider after the restart"
	ctlneed5 sign-in "failure 2 in a row, read again in $((2 * P5))s" "the provider after the restart"
	[ "$(fig5 issuer_reads)" = 0 ] || fail "the restarted server has read the issuer $(fig5 issuer_reads) times before the stored due time"
	poll5 20 "no third failed read was recorded" failures5 3
	t3=$(now5)
	[ "$(fig5 issuer_reads)" = 1 ] || fail "the restarted server read the issuer $(fig5 issuer_reads) times for one failure"
	pdec5
	say "$OUT" | tail -2 | head -1 | grep -qF "failure 3 in a row, read again in $((4 * P5))s" || fail "the last decision is not failure 3 in a row: $(say "$OUT" | tail -2)"
	say "$OUT" | tail -1 | grep -qF "    cause: the due time of provider_metadata.due_ms (field), $D5 ms on the running clock;" || fail "failure 3 is not caused by the stored due time $D5: $(say "$OUT" | tail -1)"
	[ $((t3 - t2)) -ge $((2 * P5 * 1000 - 500)) ] || fail "failure 3 came $((t3 - t2)) ms after failure 2 was read, sooner than the backoff of $((2 * P5)) s"
	say "5. kill -9 during the backoff of $((2 * P5)) s, and a start: the record still says 2 failures and due at $D5 ms; the running clock read $K5 ms after the start"
	say "   the restarted server read nothing until then; failure 3 in a row is caused by that due time, $((t3 - t2)) ms after failure 2"
	say "PASS 5.5"

	# 6. The provider is up again. The backoff of 16 s stands: nothing is read. A change to
	# the declared provider ends the backoff at once: the description and keys are recorded,
	# R0601 ends, and the failures read 0.
	# A build that fails: one that does not compare the record's attempt_rev with the
	# provider's revision reads at the stored due time, 16 s on, with that due time as cause.
	rm -f "$WORK/s5.down"
	sleep 2
	[ "$(fig5 issuer_reads)" = 1 ] || fail "the issuer was read during the backoff: issuer_reads is $(fig5 issuer_reads)"
	failures5 3 || fail "the record's failures changed during the backoff: $OUT"
	t0=$(now5)
	I5=$(at "$(idp5 0 1)" root)
	poll5 10 "the provider's description was not recorded after the change" failures5 0
	t1=$(now5)
	pdec5
	say "$OUT" | tail -2 | head -1 | grep -qF "identity provider home: read $ISS5: 1 public signing keys" || fail "the last decision does not record the read: $(say "$OUT" | tail -2)"
	say "$OUT" | tail -2 | head -1 | grep -qF "; 3 failed attempts in a row end; R0601 ends [update provider_metadata home issuer $ISS5 checked_at " || fail "the last decision does not end the failures and R0601: $(say "$OUT" | tail -2)"
	say "$OUT" | tail -1 | grep -qF "    cause: a change at $I5 to identity_provider home ($PID5);" || fail "the read is not caused by the provider's change at $I5: $(say "$OUT" | tail -1)"
	nx 0 decisions --from 1.0 --target "$PID5" --kind diagnosis
	need "R0601 ended ready" "the provider's diagnosis"
	nx 0 get identity_provider home --tenant root --field rev
	R5=$OUT
	nx 0 get provider_metadata home --tenant root
	need "     2 issuer       \"$ISS5\"" "the record after the read"
	need "    14 attempt_rev  \"$R5\"" "the record after the read"
	need "    15 failures     0" "the record after the read"
	need "    16 last_error   \"\"" "the record after the read"
	need "    17 due_ms       0" "the record after the read"
	need "    18 waiting_on   \"the next read of $DOC5, one check period (${P5}s) after this record's last entry, then every period" "the record after the read"
	say "6. the provider is up: nothing is read for 2 s of the 16 s backoff. A change to the declared provider at $I5: read and recorded within $((t1 - t0)) ms, R0601 ended, failures 0"
	say "PASS 5.6"

	# 7. At rest the provider is read once a period, and a read that finds what is recorded
	# writes nothing.
	# A build that fails: one that writes checked_at at every check adds a decision a period.
	nx 0 explain --id "$PID5"
	ctlneed5 sign-in "evaluated now, not applied: waiting until " "the provider at rest"
	ctlneed5 sign-in "(the due time of provider_metadata, period form): identity provider home: $DOC5 is read again every ${P5}s from the record's last entry; a read that finds what is recorded writes nothing" "the provider at rest"
	N5=$(pcount5)
	V5=$(meta5 rev)
	R5=$(fig5 issuer_reads)
	poll5 20 "the issuer was not read twice more in 20 s" eval '[ "$(fig5 issuer_reads)" -ge $((R5 + 2)) ]'
	[ "$(pcount5)" = "$N5" ] || fail "two reads that found what is recorded wrote $(($(pcount5) - N5)) decisions"
	[ "$(meta5 rev)" = "$V5" ] || fail "the record changed from revision $V5 to $(meta5 rev) with nothing new read"
	say "7. at rest: the issuer was read twice more, one period apart, and controller:sign-in's decisions about the provider stay $N5"
	say "PASS 5.7"

	# 8. key_rotations is raised by one: the controller writes one new version of the
	# sign-in key in the entry after the change, and no more. The write is a changeset of
	# the secret, which carries no cause; the decision that follows it, which records that
	# the provider was read for its new revision, is caused by the key's change.
	# A build that fails: one that writes the key on a timer does not write it in the next
	# entry; one that writes a version an invocation goes past version 2.
	I5=$(at "$(idp5 1 1)" root)
	NEXT5=${I5%.*}.$((${I5##*.} + 1))
	keyat5() { nx 0 secret show sign-in-key --tenant root && has "latest: v$1"; }
	poll5 10 "the sign-in key did not reach version 2" keyat5 2
	nx 0 get identity_provider home --tenant root --field rev
	R5=$OUT
	poll5 10 "the provider was not read for its new revision" eval '[ "$(meta5 attempt_rev)" = "$R5" ]'
	pdec5
	say "$OUT" | tail -2 | head -1 | grep -qF "identity provider home: read again, and it is as recorded at " || fail "the last decision is not a read that found what is recorded: $(say "$OUT" | tail -2)"
	say "$OUT" | tail -1 | grep -qF "    cause: a change at $NEXT5 to secret sign-in-key (" || fail "the key was not written in the entry after the change at $I5: the cause is $(say "$OUT" | tail -1)"
	sleep 1
	keyat5 2 || fail "the sign-in key went past version 2: $OUT"
	[ "$(say "$OUT" | grep -c 'controller:sign-in  set')" = 2 ] || fail "the sign-in key does not have two versions the controller set: $OUT"
	grep -q "the sign-in key, secret sign-in-key, is at version 2 of 2" "$D.out" || fail "the server's log does not say the key is at version 2 of 2"
	say "8. key_rotations raised at $I5: version 2 of the sign-in key was written at $NEXT5, the next entry, and no version after it"
	say "PASS 5.8"

	# 9. A restored control plane that is held. `nextgen restore` needs a backup, which the
	# home trial's script makes on Linux; here the marker it writes is written by hand into
	# the stopped store. Held, controller:sign-in returns a wait with no due time, until a
	# person says this control plane is the live one, and reads no issuer. The lift invokes
	# it. The secrets controller is not held: its provider is on this machine.
	# A build that fails: one whose sign-in function does not ask about the hold reads the
	# issuer within one period of the start.
	nx 0 get provider_metadata home --tenant root --field index
	I5=$OUT
	stop
	printf '{"at": "%s", "backup": "written-by-hand", "made": "by scripts/controllers.sh", "snapshot_index": 0, "log_last": 0, "index": "%s", "nodes_lost": [], "authenticated": true, "tokens": "%s", "held": true}\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$I5" "$TOK" >"$D/restored"
	start "$D"
	nx 0 status
	say "$OUT" | grep -q '^held  *this control plane was restored from backup written-by-hand ' || fail "status of a held control plane lacks the figure held: $OUT"
	C5=$(fig5 secret_checks)
	sleep $((P5 + P5 / 2))
	[ "$(fig5 issuer_reads)" = 0 ] || fail "a held control plane read the issuer $(fig5 issuer_reads) times"
	[ "$(fig5 secret_checks)" -gt "$C5" ] || fail "the secrets controller made no check in $((P5 + P5 / 2)) s on a held control plane"
	nx 0 explain --id "$PID5"
	ctlneed5 sign-in "evaluated now, not applied: waiting until a person says this control plane is the live one: it was restored from a backup, and until then it reads no identity provider and writes no sign-in key" "the provider on a held control plane"
	ctlneed5 sign-in "nextgen restore live" "the provider on a held control plane"
	say "$(ctl5 sign-in | grep 'evaluated now' | cut -c1-330 | sed 's/^ */    /')"
	[ "$(grep -c "controller:sign-in: this control plane was restored" "$D.out")" = 1 ] || fail "controller:sign-in logged the hold $(grep -c "controller:sign-in: this control plane was restored" "$D.out") times, not once"
	N5=$(pcount5)
	nx 0 restore live
	poll5 15 "the issuer was not read after the hold was lifted" eval '[ "$(fig5 issuer_reads)" -ge 1 ]'
	nx 0 status
	say "$OUT" | grep -q '^held  *this control plane was restored' && fail "status still has the figure held after the lift: $OUT"
	[ "$(pcount5)" = "$N5" ] || fail "the read after the lift wrote $(($(pcount5) - N5)) decisions with nothing new to record"
	say "9. held: no read of the issuer in $((P5 + P5 / 2)) s, while the secret provider was checked; explain says what the provider waits for. After restore live the issuer is read, and nothing is written"
	say "PASS 5.9"

	# 10. The audit scan invokes both controllers for every object they act on, and decides
	# nothing: it does not ask an outside system, so a value removed from the provider since
	# the last check is found by the next check, not by the scan. Two missing versions of
	# one secret open in one decision.
	# A build that fails: one whose scan asks the provider decides under the scan, and
	# `nextgen audit` exits 1; one that opens a decision a version writes two.
	T5=$(due5 secrets "$SID5")
	poll5 10 "db's due time $T5 did not pass" eval '[ "$(due5 secrets "$SID5")" != "$T5" ]'
	say "db 2" >>"$NEXTGEN_TEST_SECRET_REMOVE"
	nx 0 audit
	need "controller:secrets: 3 objects scanned, 0 decisions" "the audit scan"
	need "controller:sign-in: 1 objects scanned, 0 decisions" "the audit scan"
	say "$OUT" | sed 's/^/    /'
	poll5 15 "R0501 did not open for db's two versions" opened5 ", and for 1 more of its versions [insert diagnosis db-v1 R0501 open, insert diagnosis db-v2 R0501 open]"
	say "$OUT" | tail -1 | grep -qF "    cause: the due time of secret (period), " || fail "the decision that opened R0501 for two versions is not caused by a due time: $(say "$OUT" | tail -1)"
	[ "$(fig5 undeclared_reads)" = 0 ] || fail "undeclared_reads is $(fig5 undeclared_reads)"
	[ "$(fig5 controller_failures_held)" = 0 ] || fail "controller_failures_held is $(fig5 controller_failures_held)"
	[ "$(fig5 audit_decisions)" = 0 ] || fail "audit_decisions is $(fig5 audit_decisions)"
	# No value is in the store, its log, the server's output, or any record's last_error.
	for v in "$S5A" "$S5B" "$S5C"; do
		grep -rqF "$v" "$D" "$D.out" "$D.err" && fail "a secret's value is in the store's directory or the server's output"
	done
	say "10. nextgen audit exits 0 with a value removed since the last check: 3 secrets and 1 identity provider scanned, no decision"
	say "    the next check then opens R0501 for both of db's versions in one decision. No secret's value is in the store's directory or the server's output"
	say "PASS 5.10"
	kill -TERM "$LIM5" 2>/dev/null
	wait "$LIM5" 2>/dev/null
	kill -9 "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
	stop
	unset NEXTGEN_SECRETS_PERIOD NEXTGEN_SIGNIN_REFRESH NEXTGEN_SIGNIN_ALLOW_LOOPBACK NEXTGEN_TEST_SECRET_REMOVE
	nested_reads
fi

say ""
say "PASS"
rm -rf "$WORK"
