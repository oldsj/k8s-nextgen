#!/usr/bin/env bash
# The controller model's demonstration (plans/controllers.md, "Slices"), one
# step per slice as each is built. It needs bash 3.2 and no jq or curl, works in
# a fresh temporary directory, prints each step's result, and on any failure
# prints the step and exits 1.
#
#   scripts/controllers.sh
#   NEXTGEN=/path/to/nextgen scripts/controllers.sh   # a prebuilt binary
#   STEPS="1" scripts/controllers.sh                  # only these steps (default: 1 2)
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
STEPS=${STEPS:-"1 2"}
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
	"$BIN" fake run --server "http://$(cat "$2/nextgen.addr")" --node "$NODE" --token "$TOKEN_node" --dir "$1" --script "page=listen:8080" --time-scale "$SCALE" >>"$1/log" 2>&1 &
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
		"$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --token "$TOKEN_node" --dir "$1" --script "crash=exit:1" --time-scale "$SCALE" >>"$1/log" 2>&1 &
		FPID=$!
	}
	start "$D"
	ADDR=$(cat "$D/nextgen.addr")
	at "$X/tenant.json" root >/dev/null
	at "$X/kind-note.json" demo >/dev/null

	# 1. The declarations and the order derived from them.
	nx 0 controllers --order
	ORDER=$(say "$OUT" | tr '\n' ' ')
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 9 ] || fail "controllers --order does not list nine: $OUT"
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

say ""
say "PASS"
rm -rf "$WORK"
