#!/usr/bin/env bash
# two-tenants.sh: two tenants that can each deploy (plans/two-tenants.md), row by row. It
# makes tenants a and b under the root on a fresh store with one fake node, then runs every
# file under scripts/two-tenants.d/ in name order, one file for each slice of the plan, and
# ends with every row of the plan's table "What isolation must be shown", each as one of three
# words:
#
#   PASS <step> <what>          shown by a real request against the server (a slice's file)
#   GAP <row>: <what> ...       not true yet; the line names the slice that closes it
#   LISTED <row>: <what>: ...   not closed by this plan; the line says why
#
#   scripts/two-tenants.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.sh   # a prebuilt binary
#   TWO_TENANTS_STRICT=1 scripts/two-tenants.sh       # a GAP line fails the run (slice S2)
#   TWO_TENANTS_FILES="05 10" scripts/two-tenants.sh  # only the files whose names start so
#
# It exits 0 when every file passed, GAP lines included, unless TWO_TENANTS_STRICT=1; 1 on
# any failure. Its last line counts the rows: "two tenants: N shown, G gaps, M listed, of R
# rows"; with no gap left it is "PASS two tenants: N shown, M listed". It needs bash 3.2 and
# no jq or curl, works in a fresh temporary directory kept on failure, never touches a
# machine, and runs the server with the test hooks, where an undeclared read by a controller
# (C0101) fails it.
#
# The setup, before any file runs:
#   - tokens, all made by `token add` and enrolled: TOKEN_root (person owner, admin on the
#     root); TOKEN_a (person alice, admin, its line on tenant a) and TOKEN_b (person bob,
#     admin, its line on b); TOKEN_a_root and TOKEN_b_root, a second line of alice and of bob
#     on the root, so the same actor, for the writes that a token below the root cannot make
#     at release 8; TOKEN_a_reader (person carol, reader on a) only when the binary's seed
#     has the role reader, else empty: at release 8 enrolment refuses it P0105 and then
#     enrols no token added after it; TOKEN_node for the fake node.
#   - WRITER_a and WRITER_b: the token that writes in a and in b. TOKEN_a when a plan made
#     with it is admitted, else TOKEN_a_root; the same for b. The line "writes in a are made
#     with ..." says which.
#   - tenants a and b under the root, made by the owner; the fake node NODE (fake-a), whose
#     script is the "# fake:" lines of every file.
#   - No token is ever on a command line: each request has it in NEXTGEN_TOKEN.
#
# Adding a slice's file needs no edit here. Put scripts/two-tenants.d/NN-name.sh, NN a number
# that orders it (the plan names them: 00-seed, 10-grants, ... 71-cpu). The frame sources it
# in a subshell after the setup, so it has every variable above and these helpers:
#   say TEXT; step NAME (a heading); fail TEXT (stops the whole run, exit 1)
#   pass STEP TEXT    prints "PASS STEP TEXT"; listed ROW TEXT prints "LISTED ROW: TEXT".
#                     Print those two words only through them: the frame counts what they record.
#   nx WANT ARGS...   nextgen ARGS --dir D with the owner's token; output (stdout and stderr) in
#                     OUT, exit code in CODE; WANT is the exit code wanted, or any
#   as TOKEN WANT ARGS...   the same with TOKEN
#   has TEXT; need TEXT [WHAT]; lacks TEXT [WHAT]   about OUT
#   put_json NAME JSON      writes JSON to $WORK/NAME.json and prints that path
#   index                   the store's last index (status --field last, as the owner)
#   index_still             the same, once it has stood still for 3 s: read it so before a
#                           refusal that must not move it
#   bgpid PID               a background process the frame stops at the end
#   BIN, D (the server's directory), WORK, TOK (the token file), ROOT, NODE, ADDR (host:port)
# Its header says what it shows, in lines of this form, which may repeat:
#   # rows: ROW=STEP ROW=STEP ...   the rows of the table below it shows; STEP is the PASS
#                                   step that shows it, or LISTED for a listed row it prints
#                                   with a figure of its own
#   # fake: workload=behaviour,...  behaviours for the fake node's script, by workload name
# A row claimed by a file that exits 0 is the file's: the frame checks that it printed the
# PASS (or LISTED) line named, and fails if not. A file may also exit 2: "not run here" (a
# file that needs a machine, say); its rows stay as the table has them, and it should say
# why first. Any other exit fails the run. A file names its objects with its own prefix
# (S1's start "s1-"), so that files do not meet. A row claimed by two files fails the run.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DDIR=$ROOT/scripts/two-tenants.d
say() { printf '%s\n' "$*"; }

# The rows of the plan's table "What isolation must be shown", in its order:
# ROW|GROUP|WHAT|SLICE|TODAY. SLICE is the slice whose file shows the row, or LISTED; TODAY is
# what holds at release 8 for a gap, and the reason for a listed row.
ROWS='reads.objects|Reads|objects, history, diff, referrers, kinds of the other tenant: H0101|S1|built
reads.output|Reads|output of the other tenant|S1|built (logs.sh 1.1.4)
reads.usage|Reads|usage of the other tenant|S1|built (write-budgets.sh)
reads.explain|Reads|explain and what-if for its own tenant|R1|root only
reads.changesets|Reads|changesets, decisions, the workload view, subscribe for its own tenant|R2|root only
reads.diagnoses|Reads|diagnoses and outcomes of the other tenant|S1|objects of decision kinds, read by list
reads.secrets|Reads|secret show and secret list for its own admin|R2|root only
reads.cluster|Reads|status, controllers, waits, nodes: the cluster'"'"'s own|S1|root only, and it stays so
writes.own|Writes|plan, apply, delete, approve in its own tenant|G1|root only: a token below the root writes nothing
writes.other|Writes|the same in the other tenant, refused A0101 in the turn|G1|refused, as every write of a token below the root is, at the request
writes.writer|Writes|an object the other actor wrote: P0401|S1|built
writes.secrets|Writes|secrets: set and reveal in its own tenant|G1|root only; reveal by the writer
writes.attach|Writes|secrets: attach another writer'"'"'s|G2|open in ADR 0029
writes.volumes|Writes|volumes: a mount resolves in its own tenant (R0304); volume replace stays the root'"'"'s|S1|built
writes.tenant|Writes|its own tenant object, refused|G1|it lives in the parent; every write of a token below the root is refused
names.route|Names|a host the other routes: R0203|S1|built
names.given|Names|a host under names given to the other|G3|not built: any tenant routes any free host
names.root|Names|a domain, a gateway, the identity provider: P0209|S1|built: root only
names.object|Names|an object'"'"'s name: the same name in two tenants is two objects|S1|built
net.call|Network|a call to the other tenant'"'"'s workload cannot be written|S1|built
net.packet|Network|a packet between two tenants'"'"' instances on one node and across nodes, no call declared|N1|built by workload, never shown across tenants; needs a real node; across nodes, 75-othernode.sh'"'"'s N3.2 on two
net.outside|Network|outside naming the other'"'"'s instance address, on one node and across nodes|N1|never allowed, never shown across tenants; needs a real node; across nodes, 75-othernode.sh'"'"'s N3.3 on two
net.othernode|Network|outside naming another node'"'"'s address|N3|needs two real nodes: scripts/second-node.sh runs 75-othernode.sh on its machines
net.gateway|Network|through the gateway|LISTED|a public route is public, and a signed-in route admits everyone the one provider knows; groups on a route are home-cluster.md 1.3
res.memory|Resources|memory: a quota for a tenant|G4|a limit for each instance; no quota
res.cpu|Resources|CPU shared between tenants on a node|N2|no limit; needs a real node
res.other|Resources|processes, disk I/O, network rate|LISTED|no limit, and this plan sets none
res.bytes|Resources|volume bytes, the image cache'"'"'s size|LISTED|no quota; nothing removes images
res.room|Resources|room on a node|LISTED|placement reads declared memory placed, not a node'"'"'s capacity
node.files|The node|files and secrets of an execution: nothing of a is visible inside b|N1|a folder for each, root only; secrets in memory; needs a real node
node.volumes|The node|volumes on the node|N1|named by identity, mounted where only root reads; needs a real node
node.users|The node|host users|LISTED|no range for a tenant and no user namespace: two tenants may run as one host user; the sandbox is the boundary
node.images|The node|the image cache|LISTED|one for the node, keyed by reference, one lock held across a pull: a start'"'"'s time says whether a neighbour pulled the image, and a large pull delays a neighbour'"'"'s start; no pull credential exists yet
node.gateway|The node|the gateway|LISTED|one process serves every tenant'"'"'s routes
node.session|The node|the node'"'"'s session|LISTED|it carries the secret values of every instance placed there (ADR 0029)
cp.writes|The control plane'"'"'s share|writes: b over its write budget is refused while a applies|S1|built: the fair queue and write budgets
cp.tenants|The control plane'"'"'s share|tenants under the root: made by the root only|G1|any root token
cp.reads|The control plane'"'"'s share|reads|LISTED|a budget for each read, four readers shared, no share for a tenant
cp.subscribe|The control plane'"'"'s share|subscriptions open to a tenant, four for each actor|R2|no cap, and root only
cp.whatif|The control plane'"'"'s share|what-if|LISTED|one at a time for the whole cluster: a tenant can keep it busy'

# The files, and what each claims, read before anything starts: a row claimed twice, or a
# row the table does not have, stops the run here.
FILES=""
for f in "$DDIR"/[0-9]*.sh; do
	[ -f "$f" ] || continue
	n=$(basename "$f")
	if [ -n "${TWO_TENANTS_FILES:-}" ]; then
		keep=0
		for p in $TWO_TENANTS_FILES; do case $n in "$p"*) keep=1 ;; esac; done
		[ $keep = 1 ] || continue
	fi
	FILES="$FILES $f"
done
CLAIMS="" FAKE=""
for f in $FILES; do
	n=$(basename "$f")
	for c in $(sed -n 's/^# rows://p' "$f"); do
		r=${c%%=*}
		printf '%s\n' "$ROWS" | grep -q "^$r|" || { say "FAIL: $n claims row $r, which the table does not have" >&2; exit 1; }
		case " $CLAIMS " in *" $r="*) say "FAIL: row $r is claimed twice, the second time by $n" >&2; exit 1 ;; esac
		CLAIMS="$CLAIMS $r=${c#*=}@$n"
	done
	for s in $(sed -n 's/^# fake://p' "$f"); do FAKE="$FAKE${FAKE:+,}$s"; done
done

TMPROOT=${TMPDIR:-/tmp}
WORK=$(mktemp -d "${TMPROOT%/}/two-tenants.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
D=$WORK/main TOK=$WORK/tokens NODE=fake-a
STEP=setup PID="" NPID="" PASSED=0 OUT="" CODE=0
WORDS=$WORK/words BGPIDS=$WORK/bgpids
: >"$WORDS"
: >"$BGPIDS"
step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) and inside a file's subshell too: it stops the whole run.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p
	for p in $(cat "$BGPIDS" 2>/dev/null) $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
bgpid() { say "$1" >>"$BGPIDS"; }
pass() {
	local id=$1
	shift
	say "PASS $id $*"
	say "PASS $id" >>"$WORDS"
}
listed() {
	local id=$1
	shift
	say "LISTED $id: $*"
	say "LISTED $id" >>"$WORDS"
}
as() {
	local tok=$1 want=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
nx() {
	local want=$1
	shift
	as "$TOKEN_root" "$want" "$@"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} holds \"$1\": $OUT"; return 0; }
put_json() { printf '%s\n' "$2" >"$WORK/$1.json"; say "$WORK/$1.json"; }
index() {
	local o
	o=$(NEXTGEN_TOKEN=$TOKEN_root "$BIN" status --field last --dir "$D" 2>&1) || fail "status --field last: $o"
	say "$o"
}
# index_still: the store's last index once two reads 3 s apart are equal (at most 45 s, then the
# last read). A step that shows a refusal wrote nothing by an unmoved index reads it so: a
# controller's decision on an earlier step, a certificate's diagnosis say, may land late.
index_still() {
	local a="" b n
	for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
		b=$(index)
		[ "$a" = "$b" ] && { say "$b"; return 0; }
		a=$b
		sleep 3
	done
	index
}

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m); files:$(for f in $FILES; do printf ' %s' "$(basename "$f")"; done)"
[ -n "$FILES" ] || say "no file under scripts/two-tenants.d matches: every row is printed as the table has it"

# tok ARGS...: token add; the token is the last line.
tok() {
	local o
	o=$("$BIN" token add --file "$TOK" "$@") || fail "token add $*: $o"
	o=$(printf '%s\n' "$o" | tail -1)
	[ -n "$o" ] || fail "token add $* printed no token"
	say "$o"
}
TOKEN_root=$(tok --person owner --role admin)
TOKEN_a_root=$(tok --person alice --role admin)
TOKEN_b_root=$(tok --person bob --role admin)
TOKEN_node=$(tok --node "$NODE")
mkdir -p "$D" "$WORK/node"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale 10 >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
ADDR=$(cat "$D/nextgen.addr")
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$ADDR" --node "$NODE" --dir "$WORK/node" \
	--script "$FAKE" --time-scale 10 >>"$WORK/node.out" 2>&1 &
NPID=$!
say "server at $ADDR; fake node $NODE with the script \"$FAKE\""

put_json tenants '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"made by scripts/two-tenants.sh"}},{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/two-tenants.sh"}}]}' >/dev/null
nx 0 apply -f "$WORK/tenants.json" --tenant root
need committed "the tenants"
FIRST=$(say "$OUT" | sed -n 's/^committed at index //p')
# The tokens below the root, added once their tenants exist: the file is read again within a
# second and enrolment writes their grants.
TOKEN_a=$(tok --person alice --role admin --tenant a)
TOKEN_b=$(tok --person bob --role admin --tenant b)
TOKEN_a_reader=""
if "$BIN" debug seed 2>/dev/null | grep -o '"name":"role"[^]]*]' | grep -q '"reader"'; then
	TOKEN_a_reader=$(tok --person carol --role reader --tenant a)
	say "the seed has the role reader: carol holds reader on a"
else
	say "the seed has no role reader (release 8): no reader token is made, since enrolment would refuse it and every token after it"
fi
for t in a b; do
	eval "tk=\$TOKEN_$t"
	end=$((SECONDS + 20))
	until as "$tk" any list tenant --tenant "$t" && [ "$CODE" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the token of tenant $t reads nothing of $t after 20 s: $OUT"
		sleep 0.2
	done
done
if [ -n "$TOKEN_a_reader" ]; then
	end=$((SECONDS + 20))
	until as "$TOKEN_a_reader" any list tenant --tenant a && [ "$CODE" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the reader token of a reads nothing of a after 20 s: $OUT"
		sleep 0.2
	done
fi
# Who writes in each tenant: its own token if a plan made with it is admitted.
for t in a b; do
	eval "tk=\$TOKEN_$t; tr=\$TOKEN_${t}_root"
	put_json "probe-$t" '{"changes":[{"op":"put","kind":"workload","name":"two-tenants-probe","fields":{"image":"docker.io/library/busybox:1.37"}}]}' >/dev/null
	as "$tk" any plan -f "$WORK/probe-$t.json" --tenant "$t"
	if [ "$CODE" = 0 ]; then
		eval "WRITER_$t=\$tk"
		say "writes in $t are made with $t's own token"
	else
		case $OUT in *"error[A0101]"*) ;; *) fail "a plan with $t's own token was neither admitted nor refused A0101: $OUT" ;; esac
		eval "WRITER_$t=\$tr"
		say "writes in $t are made with the same person's line on the root: $t's own token is refused A0101 ($(say "$OUT" | head -1 | cut -c1-120))"
	fi
done
say "setup done: tenants a and b from index $FIRST"

# The files, in name order.
for f in $FILES; do
	n=$(basename "$f")
	STEP=$n
	say ""
	say "=== $n"
	(. "$f")
	rc=$?
	case $rc in
	0)
		for c in $CLAIMS; do
			case $c in *"@$n") ;; *) continue ;; esac
			r=${c%%=*} w=${c#*=}
			w=${w%@*}
			if [ "$w" = LISTED ]; then
				grep -qx "LISTED $r" "$WORDS" || fail "$n claims row $r as listed, and printed no \"LISTED $r\" line"
			else
				grep -qx "PASS $w" "$WORDS" || fail "$n claims row $r for step $w, and printed no \"PASS $w\" line"
			fi
			say "$r=$w" >>"$WORK/shown"
		done
		;;
	2) say "$n did not run here: its rows stay as the table has them" ;;
	*) fail "$n exited $rc" ;;
	esac
done

# Every row, once.
say ""
say "=== the rows of \"What isolation must be shown\""
NSHOWN=0 NGAP=0 NLISTED=0 NROWS=0
while IFS='|' read -r r g what sl today; do
	[ -n "$r" ] || continue
	NROWS=$((NROWS + 1))
	w=$(sed -n "s/^$r=//p" "$WORK/shown" 2>/dev/null)
	if [ "$w" = LISTED ] || { [ -z "$w" ] && [ "$sl" = LISTED ]; }; then
		NLISTED=$((NLISTED + 1))
		[ "$w" = LISTED ] && { say "  $r: listed above"; continue; }
		say "LISTED $r: $g, $what: $today"
	elif [ -n "$w" ]; then
		NSHOWN=$((NSHOWN + 1))
		say "  $r: shown, PASS $w"
	else
		NGAP=$((NGAP + 1))
		say "GAP $r: $g, $what. Today: $today. Closed by $sl"
	fi
done <<EOF
$ROWS
EOF
[ $((NSHOWN + NGAP + NLISTED)) = "$NROWS" ] || fail "the rows do not add up: $NSHOWN shown, $NGAP gaps, $NLISTED listed, of $NROWS"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "a controller read what it does not declare: $(cat "$NEXTGEN_READ_CHECK")"
kill -0 "$PID" 2>/dev/null || fail "the server is gone: $(tail -3 "$D.err")"
say ""
if [ "$NGAP" = 0 ]; then
	PASSED=1
	say "PASS two tenants: $NSHOWN shown, $NLISTED listed"
	exit 0
fi
say "two tenants: $NSHOWN shown, $NGAP gaps, $NLISTED listed, of $NROWS rows"
if [ "${TWO_TENANTS_STRICT:-0}" = 1 ]; then
	say "FAIL: TWO_TENANTS_STRICT=1 and $NGAP rows are gaps" >&2
	PASSED=1 # every step ran: nothing in the work directory to look at
	exit 1
fi
PASSED=1
exit 0
