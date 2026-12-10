#!/usr/bin/env bash
# The controller model's demonstration (plans/controllers.md, "Slices"), one
# step per slice as each is built. It needs bash 3.2 and no jq or curl, works in
# a fresh temporary directory, prints each step's result, and on any failure
# prints the step and exits 1.
#
#   scripts/controllers.sh
#   NEXTGEN=/path/to/nextgen scripts/controllers.sh   # a prebuilt binary
#   STEPS="1" scripts/controllers.sh                  # only these steps (default: 1)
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

say ""
say "PASS"
rm -rf "$WORK"
