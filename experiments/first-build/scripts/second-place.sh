#!/usr/bin/env bash
# second-place.sh: placement by placed memory, and R0117 for a silent node (plans/second-node.md,
# slice P, and "Build log: P"). Nothing is placed again while a node is only silent.
#
#   scripts/second-place.sh       # two fake nodes on this machine, no machine
#
# Two fake nodes, a and b, and a tenant sp. The workloads are applied one at a time, each once
# the one before is placed, so each choice reads every placement before it:
#   w1   no volume, 512Mi   on a: no memory is placed on either, and ties go by name
#   w2   no volume, 2Gi     on b: a has 512 MiB placed, b none (P.1)
#   pg   pinned volume db   on a: the smallest name, though b has less placed (P.2)
#   h    no volume, 256Mi   on a (768 MiB placed) rather than b (2 GiB); then held
#   j    a job that exits 0, on a for the same reason; then done
#   nr   declares port 8081; the fake node listens on 8080 only, so it never reads ready:
#        on a, where a held or done instance counts nothing (768 MiB against 2 GiB)
# Then node a goes silent: what-if node a silent first (P.5), then a stopped for real (P.3,
# P.4); a comes back on its state directory, as after a network cut, so its executions are
# adopted. Then the control plane is restarted with both nodes away, b back at once and a
# after Expiry but within the grace (P.6). Last, a second tenant sq, with a token of its own
# (P.7, "Build log: P fix"):
#   x    sp, no volume, 256Mi, then 768Mi: on a both times (a holds less than b's 2 GiB)
#   y    sq, no volume: placed on a, deleted, and placed on a again after x's memory changed;
#        what sq reads of each placement's reason is the same words
# P.1 and P.7 sum each node's placed memory from root's own reads of the instances and
# placements at one index, and compare it with the node chosen.
#
# It needs bash 3.2 and no jq or curl, prints each step's result, and on any failure prints the
# step and exits 1. Every nextgen command it runs is bounded. The server runs with the test
# hooks at time scale 10 (Expiry 3 s, the grace 6.5 s), and an undeclared read by a controller
# (C0101) or a read nested inside a held view fails the script.
#
# What it relies on from nextgen, beyond scripts/what-if.sh's list:
#   - controller:instances' first placement reads "W/0: first placement on N, address A", then,
#     with more than one placeable node, "; it goes to the placeable node with the least
#     declared memory placed on it, ties by name", with no figure, or for a workload that
#     mounts a volume, in the volume_node decision that fixes its pinned volume, "; it mounts a
#     volume, so it goes to the smallest name of the 2 placeable nodes (a, b), whatever memory
#     is placed on each", and in its placement "; pinned volume db, which it mounts, is fixed
#     there";
#   - the server's log line for each such choice, "the node for workload W (ID), read at I:
#     the declared memory placed on each placeable node, over every tenant: a X, b Y, so N";
#   - `get --id ID --at I --field memory`, and `list KIND --tenant T --at I` printing for each
#     object a line with its name first and its state last, then its fields as "    f = v";
#   - a token added with `token add --tenant sq` reads and writes in sq once the server has
#     read the token file again, and `explain workload W` prints "its last decision: REASON";
#   - `view workload W --field diagnosis.code` and `diagnosis.line`, and `view workload W`
#     printing a diagnosis's second line;
#   - controller:diagnoses' decisions read "W: opens error[R0117] W's node N has been silent
#     since T", "W: ready; R0117 ends", and for a workload not ready when its node returns,
#     "W: node N has a connection open again; R0117 ends (".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
STEP="" PASSED=0 OUT="" CODE=0 PID="" APID="" BPID=""
BOUND=${PLACE_BOUND:-30}

step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	[ -n "${WORK:-}" ] && say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM

bounded() {
	local secs=$1 p i=0
	shift
	"$@" >"$WORK/cmd.out" 2>&1 &
	p=$!
	while kill -0 "$p" 2>/dev/null; do
		i=$((i + 1))
		if [ $i -gt $((secs * 50)) ]; then
			kill -9 "$p" 2>/dev/null
			wait "$p" 2>/dev/null
			OUT=$(cat "$WORK/cmd.out")
			CODE=124
			return
		fi
		sleep 0.02
	done
	wait "$p"
	CODE=$?
	OUT=$(cat "$WORK/cmd.out")
}
# nas TOKEN WANT ARGS...: nextgen ARGS with TOKEN; nx is nas with the owner's token.
nas() {
	local tok=$1 want=$2
	shift 2
	bounded "$BOUND" env NEXTGEN_TOKEN="$tok" "$BIN" "$@" --dir "$D"
	[ "$CODE" = 124 ] && fail "nextgen $* did not return within $BOUND s"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
nx() {
	local want=$1
	shift
	nas "$TOKEN_owner" "$want" "$@"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
vf() { nx 0 view workload "$1" --tenant sp --field "$2"; say "$OUT"; }
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\""
		sleep 0.1
	done
}
at() {
	nx 0 apply -f "$1" --tenant sp
	need committed "$1"
}
last() { nx 0 status --field last; say "$OUT"; }
line() { say "$OUT" | grep -F -- "$1" | head -1; }

WORK=$(mktemp -d "$TMPROOT/second-place.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
SCALE=10
D=$WORK/main TOK=$WORK/tokens
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p
	for p in $APID $BPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), two fake nodes"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_a=$("$BIN" token add --file "$TOK" --node a | tail -1)
TOKEN_b=$("$BIN" token add --file "$TOK" --node b | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_a" ] && [ -n "$TOKEN_b" ] || fail "token add printed no token"
mkdir -p "$D" "$WORK/a" "$WORK/b"

STEP=setup
server() {
	local i=0
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
	PID=$!
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
		sleep 0.1
	done
	URL="http://$(cat "$D/nextgen.addr")"
}
server
SCRIPT="j=exit:0,nr=listen:8080"
fakenode() {
	local n=$1 tok
	[ "$n" = a ] && tok=$TOKEN_a || tok=$TOKEN_b
	NEXTGEN_TOKEN="$tok" "$BIN" fake run --server "$URL" --node "$n" --dir "$WORK/$n" --script "$SCRIPT" --time-scale "$SCALE" >>"$WORK/$n.log" 2>&1 &
	if [ "$n" = a ]; then APID=$!; else BPID=$!; fi
}
stopnode() {
	local p
	if [ "$1" = a ]; then p=$APID APID=""; else p=$BPID BPID=""; fi
	[ -n "$p" ] || return 0
	kill -9 "$p" 2>/dev/null
	wait "$p" 2>/dev/null
}
session() {
	local end=$((SECONDS + $1))
	while :; do
		nx any node "$2" --field session
		[ "$CODE" = 0 ] && [ -n "$OUT" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "node $2 has no session after $1 s"
		sleep 0.1
	done
}
nosession() {
	local end=$((SECONDS + $1))
	until nx any node "$2" --field session && [ "$CODE" = 0 ] && [ -z "$OUT" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "node $2 still has a session $1 s after its fake node was stopped: $OUT"
		sleep 0.1
	done
}
fakenode a
fakenode b
session 20 a
session 20 b
printf '{"changes":[{"op":"put","kind":"tenant","name":"sp","fields":{"description":"made by scripts/second-place.sh"}}]}' >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
IMG=docker.io/library/busybox:1.37
# put NAME FIELDS: apply one workload, then wait until its instance is placed or done.
put() {
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s"%s}}]}' "$1" "$IMG" "$2" >"$WORK/$1.json"
	at "$WORK/$1.json"
	local end=$((SECONDS + 30)) st
	while :; do
		st=$(vf "$1" instance.state)
		case $st in placed | done) return 0 ;; esac
		[ "$SECONDS" -ge "$end" ] && fail "$1 is \"$st\" 30 s after its apply, want placed"
		sleep 0.1
	done
}
# reason W: the reason of controller:instances' last first placement of W, read by root.
reason() {
	nx 0 decisions --from 1.0 --controller controller:instances
	say "$OUT" | grep -F " controller:instances workload $1: $1/0: first placement on " | tail -1
}

# figs: the declared memory placed on nodes a and b, in bytes, "FA FB", summed here from root's
# own reads at one index: every live instance of every tenant root reads that is placed or in
# backoff, by its current placement's memory. Root's scope reads every tenant's placements; a
# tenant's does not.
figs() {
	local at t fa=0 fb=0 ts rows node pl mem
	at=$(last)
	nx 0 list tenant --tenant root --at "$at"
	ts=$(say "$OUT" | awk '/^[^ ]/ && $NF == "live" { print $1 }')
	for t in $ts; do
		nx 0 list instance --tenant "$t" --at "$at"
		# One line for each live instance placed or in backoff: its node and placement.
		rows=$(say "$OUT" | awk '
			function out() { if (live && (st == "placed" || st == "backoff")) print node, pl }
			/^[^ ]/ { out(); live = ($NF == "live"); st = node = pl = "" }
			/^    state = / { st = $3; gsub(/"/, "", st) }
			/^    node = / { node = $3; gsub(/"/, "", node) }
			/^    placement = / { pl = $3; gsub(/"/, "", pl) }
			END { out() }')
		while read -r node pl; do
			[ -n "$pl" ] || continue
			nx 0 get --id "$pl" --at "$at" --field memory
			mem=$OUT
			case $mem in '' | *[!0-9]*) fail "placement $pl in $t has memory \"$mem\"" ;; esac
			case $node in a) fa=$((fa + mem)) ;; b) fb=$((fb + mem)) ;; esac
		done <<EOF
$rows
EOF
	done
	say "$fa $fb"
}
# least FA FB: the node the rule picks from those figures, ties by name.
least() { if [ "$1" -le "$2" ]; then say a; else say b; fi; }
# human N: N bytes as the server prints them (diag.Bytes).
human() {
	local n=$1
	if [ "$n" -ge 1073741824 ] && [ $((n % 1073741824)) = 0 ]; then say "$((n / 1073741824)) GiB"
	elif [ "$n" -ge 1048576 ] && [ $((n % 1048576)) = 0 ]; then say "$((n / 1048576)) MiB"
	elif [ "$n" -ge 1024 ] && [ $((n % 1024)) = 0 ]; then say "$((n / 1024)) KiB"
	else say "$n B"; fi
}
RULE="; it goes to the placeable node with the least declared memory placed on it, ties by name"
# chose T W FA FB: W of tenant T went to the node the rule picks from FA FB; its reason, read
# by root, names the rule; the server's log line for the choice gives the same figures.
chose() {
	local want r l got
	want=$(least "$3" "$4")
	nx 0 view workload "$2" --tenant "$1" --field instance.node
	got=$OUT
	[ "$got" = "$want" ] || fail "$2 is on node $got, want $want: root's reads give a $(human "$3"), b $(human "$4")"
	r=$(reason "$2")
	case $r in *"$RULE"*) ;; *) fail "$2's reason does not name the rule: $r" ;; esac
	l=$(grep -F "controller:instances: the node for workload $2 (" "$D.out" | tail -1)
	case $l in *"over every tenant: a $(human "$3"), b $(human "$4"), so $want, the least"*) ;; *) fail "the server's log line for $2 does not give a $(human "$3"), b $(human "$4"): $l" ;; esac
	say "    ${r#* controller:instances workload $2: }" | cut -c1-260
	say "    log: ${l#* the node for workload }" | cut -c1-260
}

step "P.1 With two fake nodes, a second workload goes to the node with less memory placed"
f=$(figs)
put w1 ',"memory":"512Mi"'
chose sp w1 $f
[ "$(vf w1 instance.node)" = a ] || fail "w1 is on node $(vf w1 instance.node), want a: no memory is placed on either and ties go by name"
F1=$f
f=$(figs)
put w2 ',"memory":"2Gi"'
chose sp w2 $f
[ "$(vf w2 instance.node)" = b ] || fail "w2 is on node $(vf w2 instance.node), want b, which has less memory placed"
say "P.1 from root's reads: w1 on a (a $(human ${F1% *}), b $(human ${F1#* }), a tie), w2 on b (a $(human ${f% *}), b $(human ${f#* })); each reason names the rule, and the server's log gives the figures"
say "PASS P.1 with two fake nodes, a second workload goes to the node with less memory placed, by the figures summed from root's reads of the placements; the reason names the rule, and the server's log gives the figures"

step "P.2 A workload that mounts a volume goes to the smallest name, as before"
printf '{"changes":[{"op":"put","kind":"volume","name":"db","fields":{"class":"pinned","size":"64Mi"}}]}' >"$WORK/db.json"
at "$WORK/db.json"
put pg ',"mounts":[{"volume":"db","path":"/data"}]'
[ "$(vf pg instance.node)" = a ] || fail "pg is on node $(vf pg instance.node), want a, the smallest name"
rp=$(reason pg)
say "    ${rp#* controller:instances workload pg: }" | cut -c1-260
case $rp in *"; pinned volume db, which it mounts, is fixed there"*) ;; *) fail "pg's reason does not say its volume is fixed there: $rp" ;; esac
nx 0 decisions --from 1.0 --kind volume_node --tenant sp
need "volume db: fixed on node a, for the first placement of pg; it mounts a volume, so it goes to the smallest name of the 2 placeable nodes (a, b), whatever memory is placed on each" "the volume_node decisions"
say "P.2 pg and its volume db on a, though b had less placed (a 512 MiB, b 2 GiB)"
say "PASS P.2 a workload that mounts a volume goes to the smallest name, as before"

# h and j go to a: a has 768 MiB placed, b 2 GiB. h is then held; j exits 0 and is done. nr
# goes to a, and never reads ready.
put h ''
[ "$(vf h instance.node)" = a ] || fail "h is on node $(vf h instance.node), want a (768 MiB placed against 2 GiB)"
put j ',"lifecycle":"job"'
[ "$(vf j instance.node)" = a ] || fail "j is on node $(vf j instance.node), want a"
waitv 30 j instance.state done
printf '{"changes":[{"op":"put","kind":"workload","name":"h","fields":{"image":"%s","hold":"recovering"}}]}' "$IMG" >"$WORK/hold.json"
at "$WORK/hold.json"
waitv 30 h instance.state held
waitv 30 h diagnosis.code R0113
put nr ',"ports":[{"port":8081}],"ready_within":"600s"'
[ "$(vf nr instance.node)" = a ] || fail "nr is on node $(vf nr instance.node), want a: a held or done instance counts nothing"
for w in w1 w2 pg; do waitv 60 "$w" ready ready; done
for w in w1 pg h j nr; do eval "G_$w=$(vf "$w" instance.generation)"; done
say "setup: on a w1, pg, h (held), j (done) and nr (never ready); on b w2"

step "P.5 what-if node a silent, asked before P.3"
nx 0 what-if node a silent
say "$OUT" | sed -n '/^instances/,/^outcomes/p' | sed 's/^/    /' | cut -c1-220
PRED=$OUT
say "P.5 asked; the answer is checked once P.3 has done it for real, below"

step "P.3 Node a stops answering: nothing on it is placed anywhere; R0117 opens on each, and closes when a returns"
I3=$(last)
stopnode a
nosession 30 a
for w in w1 pg nr; do waitv 30 "$w" diagnosis.code R0117; done
GOT=""
for w in w1 pg h j nr w2; do [ "$(vf "$w" diagnosis.code)" = R0117 ] && GOT="$GOT$w "; done
GOT=$(say "$GOT" | tr ' ' '\n' | grep . | sort | tr '\n' ' ')
[ "$GOT" = "nr pg w1 " ] || fail "R0117 is open on \"$GOT\", want nr, pg and w1"
for w in w1 pg nr; do
	l=$(vf "$w" diagnosis.line)
	case $l in "error[R0117] $w's node a has been silent since 20"*) ;; *) fail "$w's diagnosis does not name node a and since when: $l" ;; esac
	nx 0 view workload "$w" --tenant sp
	need "it stays on node a: nothing is placed again while a node is only silent" "view workload $w"
	say "    $l"
done
sleep 2 # anything controller:instances would decide after R0117 opened has been decided by now
nx 0 decisions --from "$I3" --controller controller:instances --count
[ "$OUT" = 0 ] || fail "controller:instances decided after a went silent: $(nx 0 decisions --from "$I3" --controller controller:instances && say "$OUT")"
for w in w1 pg h j nr; do
	[ "$(vf "$w" instance.node)" = a ] || fail "$w is on node $(vf "$w" instance.node), want a"
	g=$(eval echo "\$G_$w")
	[ "$(vf "$w" instance.generation)" = "$g" ] || fail "$w is at generation $(vf "$w" instance.generation), want $g: it was placed again"
done
nx 0 decisions --from "$I3" --controller controller:diagnoses
DIAG=$OUT
say "$OUT" | sed 's/^/    /' | cut -c1-220
n=$(say "$OUT" | grep -c 'opens error\[R0117\]')
[ "$n" = 3 ] || fail "controller:diagnoses opened R0117 $n times, want three: $OUT"
step "P.4 A held workload and a job that is done are left as they are"
[ "$(vf h instance.state)" = held ] || fail "h is $(vf h instance.state), want held"
[ "$(vf h diagnosis.code)" = R0113 ] || fail "h's diagnosis is $(vf h diagnosis.code), want R0113"
[ "$(vf j instance.state)" = done ] || fail "j is $(vf j instance.state), want done"
[ -z "$(vf j diagnosis.code)" ] || fail "j has a diagnosis open: $(vf j diagnosis.code)"
OUT=$DIAG
lacks "workload h:" "the diagnoses decisions"
lacks "workload j:" "the diagnoses decisions"
say "P.4 h stays held with R0113 and no decision; j stays done with no diagnosis"
say "PASS P.4 a held workload and a job that is done are left as they are"
STEP="P.3 Node a stops answering: nothing on it is placed anywhere; R0117 opens on each, and closes when a returns"
fakenode a
session 20 a
for w in w1 pg nr; do waitv 60 "$w" diagnosis.code ""; done
nx 0 decisions --from "$I3" --controller controller:diagnoses
for w in w1 pg; do need "workload $w: $w: ready; R0117 ends" "the decisions after a returned"; done
# nr reads neither ready nor failing: R0117 ends because a is back (end reason lifted).
need "workload nr: nr: node a has a connection open again; R0117 ends (" "the decisions after a returned"
nx 0 decisions --from "$I3" --controller controller:instances --count
[ "$OUT" = 0 ] || fail "controller:instances decided after a returned: $(nx 0 decisions --from "$I3" --controller controller:instances && say "$OUT")"
say "P.3 a stopped: R0117 opened on w1, pg and nr naming a and since when, saying they stay; nothing placed, no generation moved; a back: R0117 ended, on w1 and pg ready, on nr because a is back"
say "PASS P.3 a node stops answering: after its session expires, no workload on it is placed anywhere, with a volume or without; R0117 opens on each, names the node and since when and says it stays; it closes when the node returns"

STEP="P.5 what-if node a silent, asked before P.3"
OUT=$PRED
for v in "  placed  " "  restarts  " "  waits  " "  backoff  " "  decides  " "  not predicted "; do lacks "$v" "what-if node a silent"; done
for w in w1 pg h j nr; do need "  stays     $w/0 of root/sp/$w: " "what-if node a silent, $w"; done
lacks "w2/0 of root/sp/w2" "what-if node a silent"
for w in w1 pg nr; do need "  opens  R0117 for root/sp/$w: $w: opens error[R0117] $w's node a has been silent since " "what-if node a silent, $w"; done
WANT=$(say "$OUT" | sed -n 's/^  opens  R0117 for root\/sp\/\([a-z0-9]*\): .*/\1/p' | sort | tr '\n' ' ')
n=$(say "$OUT" | grep -c '^  opens  \|^  ends  ')
[ "$n" = 3 ] || fail "what-if node a silent names $n diagnoses, want R0117 three times: $OUT"
need "node a's session is taken as lost" "what-if node a silent, its limits"
[ "$WANT" = "$GOT" ] || fail "P.5 named R0117 on \"$WANT\", P.3 opened it on \"$GOT\""
say "P.5 named nothing placed and R0117 on $WANT; P.3 did the same"
say "PASS P.5 what-if node NAME silent, asked before P.3, named the same: nothing placed, and R0117 on the same workloads"

step "P.6 After a restart of the control plane with both nodes away for less than the grace, R0117 does not open"
for w in w1 w2 pg; do waitv 60 "$w" ready ready; done
stopnode a
stopnode b
kill -TERM "$PID"
wait "$PID" || fail "the server did not stop cleanly"
PID=""
server
I6=$(last)
fakenode b
# a comes back after Expiry (3 s at this scale) but within the grace (6.5 s): a deadline of the
# start plus Expiry would open R0117 on w1 and pg.
sleep 4.5
fakenode a
session 20 b
session 20 a
sleep 3 # a deadline after a came back would show by now
nx 0 decisions --from "$I6" --controller controller:diagnoses
say "$OUT" | sed 's/^/    /' | cut -c1-220
lacks "R0117" "the diagnoses decisions after the restart"
for w in w1 w2 pg nr; do [ "$(vf "$w" diagnosis.code)" != R0117 ] || fail "$w has R0117 open after the restart"; done
say "P.6 restarted with both away; b back at once, a after 4.5 s; no R0117 opened"
say "PASS P.6 after a restart of the control plane with both nodes away for less than the grace, R0117 does not open"

step "P.7 A second tenant's reads of its own placement carry no figure of the first tenant's workloads"
printf '{"changes":[{"op":"put","kind":"tenant","name":"sq","fields":{"description":"made by scripts/second-place.sh"}}]}' >"$WORK/tenant-sq.json"
nx 0 apply -f "$WORK/tenant-sq.json" --tenant root
need committed "tenant sq"
# Added once sq exists: the server reads the token file again within a second.
TOKEN_sq=$("$BIN" token add --file "$TOK" --person quinn --role admin --tenant sq | tail -1)
[ -n "$TOKEN_sq" ] || fail "token add --tenant sq printed no token"
end=$((SECONDS + 20))
until nas "$TOKEN_sq" any list tenant --tenant sq && [ "$CODE" = 0 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "sq's token reads nothing of sq after 20 s: $OUT"
	sleep 0.2
done
nas "$TOKEN_sq" any list instance --tenant sp
[ "$CODE" != 0 ] || fail "sq's token lists sp's instances: $OUT"
# sqreason I: what sq's own token reads of y's first placement after index I, through
# decisions and through explain, each with y's own address put as ADDRESS. Two lines.
sqreason() {
	local ad r e
	nas "$TOKEN_sq" 0 view workload y --tenant sq --field instance.address
	ad=$OUT
	[ -n "$ad" ] || fail "sq reads no address for y"
	nas "$TOKEN_sq" 0 decisions --from "$1" --tenant sq --controller controller:instances
	r=$(say "$OUT" | grep -F " controller:instances workload y: y/0: first placement on " | head -1)
	[ -n "$r" ] || fail "sq's decisions from $1 hold no first placement of y: $OUT"
	nas "$TOKEN_sq" 0 explain workload y --tenant sq
	e=$(say "$OUT" | grep -F "its last decision: y/0: first placement on " | head -1)
	[ -n "$e" ] || fail "sq's explain of y names no first placement as controller:instances' last decision: $OUT"
	r=${r#* controller:instances workload y: } e=${e#*its last decision: }
	say "decisions: ${r//$ad/ADDRESS}"
	say "explain:   ${e//$ad/ADDRESS}"
}
# sqput: sq applies y with its own token, and y is placed.
sqput() {
	local end=$((SECONDS + 30)) st
	printf '{"changes":[{"op":"put","kind":"workload","name":"y","fields":{"image":"%s"}}]}' "$IMG" >"$WORK/y.json"
	nas "$TOKEN_sq" 0 apply -f "$WORK/y.json" --tenant sq
	need committed "y, applied with sq's token"
	while :; do
		nas "$TOKEN_sq" 0 view workload y --tenant sq --field instance.state
		[ "$OUT" = placed ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "y is \"$OUT\" 30 s after its apply, want placed"
		sleep 0.1
	done
}
# Round 1: x of sp at 256Mi, then y of sq.
put x ',"memory":"256Mi"'
F7a=$(figs)
I7a=$(last)
sqput
chose sq y $F7a
R7a=$(sqreason "$I7a")
# Round 2: y deleted and gone, x's memory raised to 768Mi (a new generation on the same node),
# then y applied again.
nas "$TOKEN_sq" 0 delete workload y --tenant sq
end=$((SECONDS + 30))
until nas "$TOKEN_sq" any view workload y --tenant sq && [ "$CODE" != 0 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "y is still there 30 s after its delete: $OUT"
	sleep 0.1
done
NX=$(vf x instance.node)
printf '{"changes":[{"op":"put","kind":"workload","name":"x","fields":{"image":"%s","memory":"768Mi"}}]}' "$IMG" >"$WORK/x.json"
at "$WORK/x.json"
waitv 30 x instance.generation 2
waitv 30 x instance.state placed
[ "$(vf x instance.node)" = "$NX" ] || fail "x moved from $NX to $(vf x instance.node) at its new generation"
F7b=$(figs)
[ "$F7a" != "$F7b" ] || fail "root's figures are the same in both rounds ($F7a): x's memory did not change what is placed"
[ "$(least $F7a)" = "$(least $F7b)" ] || fail "the choice changes between the rounds: $F7a against $F7b"
I7b=$(last)
sqput
chose sq y $F7b
R7b=$(sqreason "$I7b")
say "$R7a" | sed 's/^/    round 1 /' | cut -c1-260
say "$R7b" | sed 's/^/    round 2 /' | cut -c1-260
case $R7a in *"$RULE"*) ;; *) fail "sq's reads of y's reason do not name the rule: $R7a" ;; esac
[ "$R7a" = "$R7b" ] || fail "what sq reads of y's placement differs with sp's x at 256Mi and at 768Mi:
$R7a
$R7b"
say "P.7 root's reads: a $(human ${F7a% *}), b $(human ${F7a#* }) with x at 256Mi; a $(human ${F7b% *}), b $(human ${F7b#* }) with x at 768Mi; y on $(least $F7a) both times; sq's decisions and explain read the same words, y's own address aside"
say "PASS P.7 a tenant's reads of its own placement carry no figure of another tenant's workloads: the reason is the same words whatever the other tenant has placed"

STEP=end
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status undeclared_reads is $OUT"
say "undeclared_reads $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
PASSED=1
say ""
say "second-place.sh: 7 of 7 passed"
