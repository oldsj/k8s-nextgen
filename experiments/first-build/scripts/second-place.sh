#!/usr/bin/env bash
# second-place.sh: placement by placed memory, and R0117 for a silent node (plans/second-node.md,
# slice P, and "Build log: P"); then replace now when declared (plans/release-12.md, slice R).
# Nothing is placed again while a node is only silent, unless the workload declares cut_off:
# replace-now and mounts no volume.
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
# Then slice R, on the same cluster:
#   rn   sp, no volume, cut_off replace-now: on a (a and b hold 2 GiB each, ties by name)
#   h, j declare cut_off replace-now too, h still held and j still done
# R.3 is asked first: replace-now with a mount is refused at plan. Then what-if node a silent
# (R.5), and a is stopped: rn is placed again on b; w1, nr, pg, x and y stay with R0117 open
# (R.1, R.2). a comes back on its state directory: it is sent no rn, and stops its copy, whose
# reports are refused (R.4). The control plane is restarted with a back at once and b, which
# holds rn now, after 4.5 s (R.6). h and j are as they were (R.7). Last, a then b are stopped,
# so no node can take rn, and a comes back (R.8). The audit scan ends it.
#
# Before the audit scan, a mount of a pinned volume fixed elsewhere, on the same cluster
# (plans/release-12.md, "Build log: a mount of a volume fixed elsewhere"). vfix fixes pinned
# volumes va1 and va2 on a, and is deleted. v1, v2 and v3 have no volume and go to b, which
# then holds less memory than a. v1 is given va1 and is restarted on a (V.1). v3 is given vn,
# a new pinned volume fixed nowhere: vn is fixed on b, and v3 restarts there (V.3). a is
# stopped, and v2 is given va2: it stays at generation 1 on b, and explain says it waits for a;
# once a returns it is restarted there (V.2).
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
#     "W: node N has a connection open again; R0117 ends (";
#   - R0117's then, in `view workload W`: "it stays on node N: nothing is placed again while a
#     node is only silent, unless the workload says it may be, with the line cut_off:
#     replace-now", "it mounts volume V, which is on node N, so it stays there", and "it
#     declares cut_off: replace-now, and no other node can take it: no other node has a
#     connection open that offers isolation class sandbox";
#   - controller:instances' replacement reads "W/0: placed again as generation G on N: node M
#     has not been heard since T and its session has expired", and its placement's reason is
#     lost; controller:diagnoses' end of R0117 for an instance placed elsewhere reads "W: W/0 is
#     placed again on node N, as generation G; R0117 ends", with end_reason lifted;
#   - `get instance W/0 --tenant T --field placement`, `get --id ID --field reason`, and
#     `get diagnosis W/0 --tenant T --field end_reason` for the last diagnosis of W/0;
#   - fake run's `--test-frames FILE`, one received frame a line, an Assign's starting
#     {"assign":, and its log line "report N: E0102 instance ID is not placed on node N"; the
#     fake node's DIR/instances.json, each execution's "instance" before its "stopped_at";
#   - plan's refusal "error[P0108] W.cut_off: workload W mounts volume V, which is fixed on its
#     node, so it cannot be placed elsewhere while that node is silent", exit 2;
#   - `audit` exits 0 with no C0102, and `status --field audit_decisions` and undeclared_reads.
#   - controller:instances' restart for a revision that mounts a pinned volume fixed on another
#     node reads "W/0: revision R needs a new generation; restart as generation G on N, failures
#     in a row reset; it moves from node M; pinned volume V, which it mounts, is fixed there";
#     while N has no session, explain reads "waiting for node N to have a session, to restart
#     W/0 for revision R: a pinned volume it mounts is fixed there, and it is placed nowhere
#     else; generation G stays on M until then"; a volume fixed nowhere is fixed first by a
#     decision reading "volume V: fixed on node N, for the restart of W/0 at revision R";
#   - `delete workload W` leaves its pinned volumes fixed where they are.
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
# R0117's then for a workload with no volume that says nothing, on node a.
STAYS="it stays on node a: nothing is placed again while a node is only silent, unless the workload says it may be, with the line cut_off: replace-now"
# fakenode N [ARGS...]: fake node N on its state directory, with any further fake run arguments.
fakenode() {
	local n=$1 tok
	shift
	[ "$n" = a ] && tok=$TOKEN_a || tok=$TOKEN_b
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$tok" "$BIN" fake run --server "$URL" --node "$n" --dir "$WORK/$n" --script "$SCRIPT" --time-scale "$SCALE" "$@" >>"$WORK/$n.log" 2>&1 &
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
	if [ "$w" = pg ]; then
		need "it mounts volume db, which is on node a, so it stays there" "view workload $w"
	else
		need "$STAYS" "view workload $w"
	fi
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

# ======================================================================================
# Slice R: replace now when declared (plans/release-12.md).

# quiet: wait until two reads of the store's index three seconds apart are equal, so that a step
# that compares the index before and after is not upset by a decision for an earlier step.
quiet() {
	local end=$((SECONDS + 40)) i0 i1
	i0=$(last)
	while :; do
		sleep 3
		i1=$(last)
		[ "$i0" = "$i1" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "the store's index did not stand still for three seconds within 40 s: $i0, then $i1"
		i0=$i1
	done
}
# copy ID: instance ID's execution in fake node a's state file: running, stopped, or gone.
copy() {
	[ -f "$WORK/a/instances.json" ] || { say gone; return; }
	awk -v id="$1" '
		!f && index($0, "\"instance\": \"" id "\"") { f = 1 }
		f && /"stopped_at"/ { print (($0 ~ /null/) ? "running" : "stopped"); done = 1; exit }
		END { if (!done) print "gone" }' "$WORK/a/instances.json"
}
# since W: the time W's R0117 line says its node has been silent since.
since() {
	nx 0 view workload "$1" --tenant sp --field diagnosis.line
	say "$OUT" | sed -n 's/.* has been silent since \([0-9][0-9TZ:+-]*\).*/\1/p' | head -1
}
# r0117: the workloads with R0117 open, as T/W, sorted, on one line.
r0117() {
	local got="" tw
	for tw in sp/w1 sp/w2 sp/pg sp/h sp/j sp/nr sp/x sp/rn sq/y; do
		nx 0 view workload "${tw#*/}" --tenant "${tw%/*}" --field diagnosis.code
		[ "$OUT" = R0117 ] && got="$got$tw "
	done
	say "$got" | tr ' ' '\n' | grep . | sort | tr '\n' ' '
}
# vy F: y's field F, read in tenant sq.
vy() { nx 0 view workload y --tenant sq --field "$1"; say "$OUT"; }
# ninst I: how many decisions controller:instances made from index I.
ninst() { nx 0 decisions --from "$1" --controller controller:instances --count; say "$OUT"; }

step "R setup: rn declares cut_off replace-now and mounts no volume; h and j declare it too"
f=$(figs)
put rn ',"cut_off":"replace-now"'
chose sp rn $f
[ "$(vf rn instance.node)" = a ] || fail "rn is on node $(vf rn instance.node), want a"
printf '{"changes":[{"op":"put","kind":"workload","name":"h","fields":{"image":"%s","hold":"recovering","cut_off":"replace-now"}}]}' "$IMG" >"$WORK/h-cut.json"
at "$WORK/h-cut.json"
printf '{"changes":[{"op":"put","kind":"workload","name":"j","fields":{"image":"%s","lifecycle":"job","cut_off":"replace-now"}}]}' "$IMG" >"$WORK/j-cut.json"
at "$WORK/j-cut.json"
for w in h j rn; do
	nx 0 get workload "$w" --tenant sp --field cut_off
	[ "$OUT" = replace-now ] || fail "$w reads cut_off \"$OUT\", want replace-now"
done
for w in w1 w2 pg x rn; do waitv 60 "$w" ready ready; done
[ "$(vf h instance.state)" = held ] || fail "h is $(vf h instance.state) after it declared replace-now, want held"
[ "$(vf j instance.state)" = done ] || fail "j is $(vf j instance.state) after it declared replace-now, want done"
quiet
for w in w1 pg h j nr x rn; do eval "G_$w=$(vf "$w" instance.generation)"; done
G_y=$(vy instance.generation)
G1=$((G_rn + 1)) F_rn=$(vf rn instance.failures) RNID=$(vf rn instance.id)
say "setup: rn on a at generation $G_rn, failures $F_rn; h held and j done, each declaring replace-now; w1, pg, nr, x and y on a, w2 on b"

step "R.5 what-if node a silent, asked before R.1"
nx 0 what-if node a silent
say "$OUT" | sed -n '/^instances/,/^outcomes/p' | sed 's/^/    /' | cut -c1-220
PREDR=$OUT
I_R=$(last)
say "R.5 asked at index $I_R; the answer is checked once R.1 has done it for real, below"

step "R.1 Node a stops answering: rn, which declares cut_off replace-now, is placed again on b"
stopnode a
nosession 30 a
waitv 30 rn instance.node b
waitv 30 pg diagnosis.code R0117
[ "$(vf rn instance.generation)" = "$G1" ] || fail "rn is at generation $(vf rn instance.generation) on b, want $G1, its next"
[ "$(vf rn instance.failures)" = "$F_rn" ] || fail "rn's failures in a row are $(vf rn instance.failures), want $F_rn: a failure was counted"
nx 0 get instance rn/0 --tenant sp --field placement
PL=$OUT
nx 0 get --id "$PL" --field reason
[ "$OUT" = lost ] || fail "rn's placement $PL at generation $G1 has reason \"$OUT\", want lost"
nx 0 get --id "$PL" --field node
[ "$OUT" = b ] || fail "rn's placement $PL is on node \"$OUT\", want b"
T=$(since pg)
[ -n "$T" ] || fail "pg's R0117 names no time: $(vf pg diagnosis.line)"
nx 0 decisions --from "$I_R" --controller controller:instances
RL=$(say "$OUT" | grep -F " controller:instances workload rn: rn/0: placed again as generation $G1 on b: node a has not been heard since $T and its session has expired" | head -1)
[ -n "$RL" ] || fail "controller:instances' decisions from $I_R hold no replacement of rn naming node a and $T, the time pg's R0117 gives: $OUT"
say "    ${RL#* controller:instances workload rn: }" | cut -c1-300
[ -z "$(vf rn diagnosis.code)" ] || fail "rn has $(vf rn diagnosis.code) open: $(vf rn diagnosis.line)"
nx 0 decisions --from "$I_R" --controller controller:diagnoses
lacks "workload rn:" "controller:diagnoses' decisions after a stopped"
say "R.1 rn on b at generation $G1, from $G_rn on a; placement reason lost; failures $F_rn, unchanged; the reason names node a and $T, which pg's R0117 also gives; no diagnosis on rn"
say "PASS R.1 a workload with cut_off replace-now: after its node's session expires it is placed again on the other node as its next generation, reason lost, naming the node and when it was last heard, with no failure counted; R0117 does not open"

step "R.2 A workload with no volume that says nothing stays, and R0117 names the line that would move it"
# a's session expired before R.1 ended (pg's R0117 is open): anything controller:instances
# would decide at that expiry has been decided once this sleep ends.
sleep 2
for w in w1 pg h j nr x; do
	[ "$(vf "$w" instance.node)" = a ] || fail "$w is on node $(vf "$w" instance.node), want a: it was placed again"
	g=$(eval echo "\$G_$w")
	[ "$(vf "$w" instance.generation)" = "$g" ] || fail "$w is at generation $(vf "$w" instance.generation), want $g: it was placed again"
done
[ "$(vy instance.node)" = a ] && [ "$(vy instance.generation)" = "$G_y" ] || fail "y in sq is on node $(vy instance.node) at generation $(vy instance.generation), want a at $G_y"
for w in w1 nr x; do waitv 30 "$w" diagnosis.code R0117; done
end=$((SECONDS + 30))
until [ "$(vy diagnosis.code)" = R0117 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "y in sq has \"$(vy diagnosis.code)\" open 30 s after a stopped, want R0117"
	sleep 0.1
done
for w in w1 nr x; do
	nx 0 view workload "$w" --tenant sp
	need "$STAYS" "view workload $w"
done
nx 0 view workload y --tenant sq
need "$STAYS" "view workload y in sq"
nx 0 view workload pg --tenant sp
need "it mounts volume db, which is on node a, so it stays there" "view workload pg"
nx 0 decisions --from "$I_R" --controller controller:instances
say "$OUT" | sed 's/^/    /' | cut -c1-160
n=$(say "$OUT" | grep -c ' controller:instances workload rn: ')
[ "$(ninst "$I_R")" = 1 ] && [ "$n" = 1 ] || fail "controller:instances made $(ninst "$I_R") decisions from $I_R, want one, rn's: $OUT"
GOT_R=$(r0117)
[ "$GOT_R" = "sp/nr sp/pg sp/w1 sp/x sq/y " ] || fail "R0117 is open on \"$GOT_R\", want nr, pg, w1, x and sq's y"
say "R.2 w1, nr, x and sq's y stay on a with R0117 naming the line; pg stays with R0117 naming its volume; one decision by controller:instances, rn's"
say "PASS R.2 a workload with no volume that says nothing is placed nowhere; R0117's then says it stays and names cut_off: replace-now as the line that would move it"

step "R.3 replace-now with a mount is refused at plan"
quiet
B3=$(last)
printf '{"changes":[{"op":"put","kind":"volume","name":"rv","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"rp","fields":{"image":"%s","cut_off":"replace-now","mounts":[{"volume":"rv","path":"/data"}]}}]}' "$IMG" >"$WORK/rp.json"
nx 2 plan -f "$WORK/rp.json" --tenant sp
need "error[P0108] rp.cut_off: workload rp mounts volume rv, which is fixed on its node, so it cannot be placed elsewhere while that node is silent: remove cut_off, or keep it at stay" "plan of rp"
say "    $(line 'error[P0108]')" | cut -c1-220
nx any apply -f "$WORK/rp.json" --tenant sp
[ "$CODE" != 0 ] || fail "apply of rp exited 0: $OUT"
need "error[P0108] rp.cut_off: " "apply of rp"
[ "$(last)" = "$B3" ] || fail "the store's index moved from $B3 to $(last)"
nx any get volume rv --tenant sp
[ "$CODE" != 0 ] || fail "volume rv was written: $OUT"
nx any get workload rp --tenant sp
[ "$CODE" != 0 ] || fail "workload rp was written: $OUT"
say "R.3 plan exits 2 and apply refuses with P0108; the index stays $B3; neither rv nor rp exists"
say "PASS R.3 a workload that mounts a volume and declares replace-now is refused at plan [replace-pinned], and writes nothing"

step "R.4 Node a returns: it is not sent rn, it stops its copy, and its reports about that copy are refused"
[ "$(copy "$RNID")" = running ] || fail "fake node a's state holds rn's copy as $(copy "$RNID") before a returns, want running"
fakenode a --test-frames "$WORK/a.frames"
session 20 a
t0=$SECONDS
until [ "$(copy "$RNID")" != running ]; do
	[ $((SECONDS - t0)) -ge 10 ] && fail "a's copy of rn still runs 10 s after a's session opened, its stop grace"
	sleep 0.1
done
ST=$((SECONDS - t0)) CP=$(copy "$RNID")
end=$((SECONDS + 20))
until grep -qF "E0102 instance $RNID is not placed on node a" "$WORK/a.log"; do
	[ "$SECONDS" -ge "$end" ] && fail "a's log holds no refusal E0102 of a report about rn: $(tail -5 "$WORK/a.log")"
	sleep 0.1
done
NE=$(grep -cF "E0102 instance $RNID is not placed on node a" "$WORK/a.log")
NA=$(grep -c '^{"assign":' "$WORK/a.frames")
[ "$NA" -ge 1 ] || fail "fake node a received no assignment set"
grep '^{"assign":' "$WORK/a.frames" | grep -qF "$RNID" && fail "an assignment set sent to a names rn ($RNID)"
for w in w1 pg nr; do waitv 60 "$w" diagnosis.code ""; done
sleep 2
[ "$(vf rn instance.node)" = b ] && [ "$(vf rn instance.generation)" = "$G1" ] || fail "rn is on node $(vf rn instance.node) at generation $(vf rn instance.generation), want b at $G1"
[ "$(ninst "$I_R")" = 1 ] || fail "controller:instances made $(ninst "$I_R") decisions from $I_R, want one, rn's replacement: $(nx 0 decisions --from "$I_R" --controller controller:instances && say "$OUT")"
NA=$(grep -c '^{"assign":' "$WORK/a.frames")
grep '^{"assign":' "$WORK/a.frames" | grep -qF "$RNID" && fail "an assignment set sent to a names rn ($RNID)"
say "R.4 a's $NA assignment sets name no rn; its copy $CP within $ST s of its session (stop grace 10 s); $NE of its reports refused E0102 for rn; rn on b at $G1, and controller:instances decided nothing more"
say "PASS R.4 the node returns: it is not sent the replaced instance, its copy stops within the stop grace, reports about that copy are refused E0102, and the instance stays where it was placed again"

STEP="R.5 what-if node a silent, asked before R.1"
OUT=$PREDR
need "  restarts  rn/0 of root/sp/rn: generation $G_rn to $G1 on node b, reason lost, failures $F_rn (unchanged), last end " "what-if node a silent, rn"
n=$(say "$OUT" | grep -c '^  restarts  ')
[ "$n" = 1 ] || fail "what-if node a silent names $n restarts, want rn's alone: $OUT"
for v in "  placed  " "  waits  " "  backoff  " "  decides  "; do lacks "$v" "what-if node a silent"; done
for tw in sp/w1 sp/pg sp/h sp/j sp/nr sp/x sq/y; do
	w=${tw#*/} g=$(eval echo "\$G_${tw#*/}")
	l=$(line "  stays     $w/0 of root/$tw: ")
	case $l in *" on node a, generation $g, "*) ;; *) fail "what-if node a silent does not say $w stays on a at generation $g: $l" ;; esac
done
lacks "w2/0 of root/sp/w2" "what-if node a silent"
lacks "  opens  R0117 for root/sp/rn:" "what-if node a silent"
WANT=$(say "$OUT" | sed -n 's/^  opens  R0117 for root\/\([a-z]*\/[a-z0-9]*\): .*/\1/p' | sort | tr '\n' ' ')
need "node a's session is taken as lost" "what-if node a silent, its limits"
[ "$WANT" = "$GOT_R" ] || fail "R.5 named R0117 on \"$WANT\", R.1 and R.2 opened it on \"$GOT_R\""
say "R.5 named rn restarting on b, generation $G_rn to $G1, reason lost, and R0117 on $WANT; the rest stays on a at its generation. R.1 and R.2 did the same"
say "PASS R.5 what-if node NAME silent, asked before R.1, named the instances, nodes and generations that were then decided"

step "R.6 After a restart of the control plane with both nodes away for less than the grace, nothing is placed again"
for w in w1 w2 pg rn; do waitv 60 "$w" ready ready; done
stopnode a
stopnode b
kill -TERM "$PID"
wait "$PID" || fail "the server did not stop cleanly"
PID=""
server
I6R=$(last)
fakenode a
# b, which holds rn now, comes back after Expiry (3 s at this scale) but within the grace
# (6.5 s): a deadline of the start plus Expiry would place rn again on a.
sleep 4.5
fakenode b
session 20 a
session 20 b
sleep 3 # a deadline after b came back would show by now
nx 0 decisions --from "$I6R" --controller controller:instances
say "$OUT" | sed 's/^/    /' | cut -c1-220
[ "$(ninst "$I6R")" = 0 ] || fail "controller:instances decided after the restart: $OUT"
[ "$(vf rn instance.node)" = b ] && [ "$(vf rn instance.generation)" = "$G1" ] || fail "rn is on node $(vf rn instance.node) at generation $(vf rn instance.generation), want b at $G1"
nx 0 decisions --from "$I6R" --controller controller:diagnoses
lacks "R0117" "the diagnoses decisions after the restart"
say "R.6 restarted with both away; a back at once, b, which holds rn, after 4.5 s; no decision by controller:instances, rn on b at $G1, no R0117"
say "PASS R.6 after a restart of the control plane with both nodes away for less than the grace, nothing is placed again"

step "R.7 A held workload and a job that is done are left as they are, whatever they declare"
[ "$(vf h instance.state)" = held ] || fail "h is $(vf h instance.state), want held"
[ "$(vf h diagnosis.code)" = R0113 ] || fail "h's diagnosis is $(vf h diagnosis.code), want R0113"
[ "$(vf j instance.state)" = done ] || fail "j is $(vf j instance.state), want done"
[ -z "$(vf j diagnosis.code)" ] || fail "j has a diagnosis open: $(vf j diagnosis.code)"
for w in h j; do
	g=$(eval echo "\$G_$w")
	[ "$(vf "$w" instance.node)" = a ] && [ "$(vf "$w" instance.generation)" = "$g" ] || fail "$w is on node $(vf "$w" instance.node) at generation $(vf "$w" instance.generation), want a at $g"
done
for ctl in instances diagnoses; do
	nx 0 decisions --from "$I_R" --controller "controller:$ctl"
	lacks "workload h:" "controller:$ctl's decisions from $I_R"
	lacks "workload j:" "controller:$ctl's decisions from $I_R"
done
say "R.7 h, declaring replace-now, stays held on a with R0113; j, declaring it, stays done on a with no diagnosis; neither controller decided about either from $I_R, across a's silence and a restart"
say "PASS R.7 a held workload and a job that is done are left as they are, whatever they declare"

step "R.8 replace-now with no other placeable node stays, and moves once a node is placeable"
I8=$(last)
stopnode a
nosession 30 a
stopnode b
nosession 30 b
waitv 30 rn diagnosis.code R0117
nx 0 view workload rn --tenant sp
need "it declares cut_off: replace-now, and no other node can take it: no other node has a connection open that offers isolation class sandbox" "view workload rn"
say "    $(vf rn diagnosis.line)" | cut -c1-200
[ "$(vf rn instance.node)" = b ] && [ "$(vf rn instance.generation)" = "$G1" ] || fail "rn is on node $(vf rn instance.node) at generation $(vf rn instance.generation) with no node placeable, want b at $G1"
[ "$(ninst "$I8")" = 0 ] || fail "controller:instances decided with no node placeable: $(nx 0 decisions --from "$I8" --controller controller:instances && say "$OUT")"
fakenode a
session 20 a
G2=$((G1 + 1))
waitv 30 rn instance.node a
[ "$(vf rn instance.generation)" = "$G2" ] || fail "rn is at generation $(vf rn instance.generation) on a, want $G2"
nx 0 get instance rn/0 --tenant sp --field placement
nx 0 get --id "$OUT" --field reason
[ "$OUT" = lost ] || fail "rn's placement at generation $G2 has reason \"$OUT\", want lost"
waitv 30 rn diagnosis.code ""
nx 0 decisions --from "$I8" --controller controller:diagnoses
EL=$(say "$OUT" | grep -F " controller:diagnoses workload rn: rn: rn/0 is placed again on node a, as generation $G2; R0117 ends" | head -1)
[ -n "$EL" ] || fail "controller:diagnoses' decisions from $I8 hold no end of rn's R0117 naming node a: $OUT"
say "    ${EL#* controller:diagnoses workload rn: }" | cut -c1-200
nx 0 get diagnosis rn/0 --tenant sp --field end_reason
[ "$OUT" = lifted ] || fail "rn's R0117 ended with reason \"$OUT\", want lifted"
fakenode b
session 20 b
say "R.8 a then b stopped: rn stayed on b at $G1 with R0117 saying no other node can take it; a back: rn on a at $G2, reason lost, and R0117 ended lifted naming node a"
say "PASS R.8 replace-now with no other placeable node stays, and R0117 says no other node can take it; once one is placeable the instance is placed there, and R0117 ends lifted, naming that node"

# ======================================================================================
# A mount of a pinned volume fixed elsewhere (plans/release-12.md, "Build log: a mount of a
# volume fixed elsewhere"): a placed workload given a mount of a pinned volume is restarted
# where the volume is fixed, or waits for that node, and a volume fixed nowhere is fixed first
# on the instance's node.

# vplace W: apply W with no volume, on b, the node the rule picks from root's reads.
vplace() {
	local f
	f=$(figs)
	[ "$(least $f)" = b ] || fail "the rule picks node a for $1 (a $(human ${f% *}), b $(human ${f#* })), and V wants it on b"
	put "$1" ''
	[ "$(vf "$1" instance.node)" = b ] || fail "$1 is on node $(vf "$1" instance.node), want b"
	[ "$(vf "$1" instance.generation)" = 1 ] || fail "$1 is at generation $(vf "$1" instance.generation), want 1"
}
# vmount W VOL [CHANGES]: W given a mount of VOL at /data, after any CHANGES in the same changeset.
vmount() {
	printf '{"changes":[%s{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","mounts":[{"volume":"%s","path":"/data"}]}}]}' "${3:-}" "$1" "$IMG" "$2" >"$WORK/$1-mount.json"
	at "$WORK/$1-mount.json"
}
# vreason I W: controller:instances' last decision about W from index I, after "W: ".
vreason() {
	nx 0 decisions --from "$1" --controller controller:instances
	say "$OUT" | grep -F " controller:instances workload $2: " | tail -1 | sed "s/.* controller:instances workload $2: //"
}
# vplacement W: the reason of W's current placement.
vplacement() {
	nx 0 get instance "$1/0" --tenant sp --field placement
	nx 0 get --id "$OUT" --field reason
	say "$OUT"
}

step "V setup: pinned volumes va1 and va2 fixed on a, with no workload attaching them"
printf '{"changes":[{"op":"put","kind":"volume","name":"va1","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"volume","name":"va2","fields":{"class":"pinned","size":"64Mi"}}]}' >"$WORK/va.json"
at "$WORK/va.json"
put vfix ',"mounts":[{"volume":"va1","path":"/a1"},{"volume":"va2","path":"/a2"}]'
[ "$(vf vfix instance.node)" = a ] || fail "vfix is on node $(vf vfix instance.node), want a, the smallest name"
nx 0 decisions --from 1.0 --kind volume_node --tenant sp
for vol in va1 va2; do need "volume $vol: fixed on node a, for the first placement of vfix" "the volume_node decisions"; done
# A pinned volume is attached by one workload (R0302): vfix goes, and the volumes stay on a.
nx 0 delete workload vfix --tenant sp
end=$((SECONDS + 30))
until nx any view workload vfix --tenant sp && [ "$CODE" != 0 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "vfix is still there 30 s after its delete: $OUT"
	sleep 0.1
done
say "setup: va1 and va2 fixed on a by vfix's first placement; vfix deleted and gone"

step "V.1 A workload placed on b, given a mount of a pinned volume fixed on a, is restarted on a"
vplace v1
IV1=$(last)
vmount v1 va1
waitv 30 v1 instance.generation 2
[ "$(vf v1 instance.node)" = a ] || fail "v1 is at generation 2 on node $(vf v1 instance.node), want a, where va1 is fixed: it was restarted where it was"
[ "$(vplacement v1)" = revision ] || fail "v1's placement at generation 2 has reason \"$(vplacement v1)\", want revision"
VR=$(vreason "$IV1" v1)
case $VR in "v1/0: revision "*" needs a new generation; restart as generation 2 on a, failures in a row reset; it moves from node b; pinned volume va1, which it mounts, is fixed there ["*) ;;
*) fail "v1's restart does not say it moves from b to a for va1: $VR" ;; esac
say "    $VR" | cut -c1-260
waitv 60 v1 ready ready
say "V.1 v1 on b at generation 1; given va1, fixed on a: on a at generation 2, placement reason revision, ready; the reason names b and va1"
say "PASS V.1 a placed workload given a mount of a pinned volume fixed on another node is restarted on that node, and its reason says it moves there for that volume"

step "V.3 A workload placed on b, given a mount of a pinned volume fixed nowhere, has it fixed on b and starts there"
vplace v3
IV3=$(last)
vmount v3 vn '{"op":"put","kind":"volume","name":"vn","fields":{"class":"pinned","size":"64Mi"}},'
waitv 30 v3 instance.generation 2
[ "$(vf v3 instance.node)" = b ] || fail "v3 is at generation 2 on node $(vf v3 instance.node), want b, where it ran"
nx 0 decisions --from "$IV3" --kind volume_node --tenant sp
FL=$(say "$OUT" | grep -F "volume vn: fixed on node b, for the restart of v3/0 at revision " | head -1)
[ -n "$FL" ] || fail "no decision from $IV3 fixes vn on node b for v3's restart: $OUT"
say "    volume ${FL#*: volume }" | cut -c1-200
VR=$(vreason "$IV3" v3)
case $VR in "v3/0: revision "*" needs a new generation; restart as generation 2 on b, failures in a row reset ["*) ;;
*) fail "v3's restart is not on b: $VR" ;; esac
waitv 60 v3 ready ready
say "V.3 v3 on b at generation 1; given vn, fixed nowhere: vn fixed on b first, then v3 on b at generation 2, ready"
say "PASS V.3 a placed workload given a mount of a pinned volume fixed nowhere has the volume fixed on its node first, and is restarted there"

step "V.2 With a silent, a workload on b given a mount of a pinned volume fixed on a waits for a, and is not started on b"
vplace v2
stopnode a
nosession 30 a
IV2=$(last)
vmount v2 va2
sleep 2 # anything controller:instances would decide for v2 has been decided by now
[ "$(vf v2 instance.node)" = b ] && [ "$(vf v2 instance.generation)" = 1 ] || fail "v2 is on node $(vf v2 instance.node) at generation $(vf v2 instance.generation) with a silent, want b at 1"
nx 0 decisions --from "$IV2" --controller controller:instances
lacks " controller:instances workload v2: " "controller:instances' decisions from $IV2"
nx 0 explain workload v2 --tenant sp
need "waiting for node a to have a session, to restart v2/0 for revision " "explain workload v2"
need "a pinned volume it mounts is fixed there, and it is placed nowhere else; generation 1 stays on b until then" "explain workload v2"
say "    $(line 'waiting for node a to have a session')" | cut -c1-260
fakenode a
session 20 a
waitv 30 v2 instance.generation 2
[ "$(vf v2 instance.node)" = a ] || fail "v2 is at generation 2 on node $(vf v2 instance.node) once a returned, want a"
[ "$(vplacement v2)" = revision ] || fail "v2's placement at generation 2 has reason \"$(vplacement v2)\", want revision"
waitv 60 v2 ready ready
say "V.2 a stopped; v2 given va2, fixed on a: no decision, v2 stays at generation 1 on b, and explain says it waits for a; a back: v2 on a at generation 2, reason revision, ready"
say "PASS V.2 with the volume's node silent, the restart waits for that node and is not started where the instance is; explain says what it waits for, and the restart goes there once the node returns"

STEP=end
for w in w1 w2 pg rn; do waitv 60 "$w" ready ready; done
quiet
nx any audit
[ "$CODE" = 0 ] || fail "the audit scan did not end clean: $OUT"
lacks "C0102" "the audit scan"
grep -F 'a trigger was missed' "$D.out" && fail "the server logged a decision of the audit scan"
nx 0 status --field audit_decisions
AD=$OUT
nx 0 status --field undeclared_reads
UR=$OUT
[ "$AD" = 0 ] && [ "$UR" = 0 ] || fail "status: audit_decisions $AD, undeclared_reads $UR"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
say "undeclared_reads $UR, audit_decisions $AD"
say "PASS status reads undeclared_reads 0, and the audit scan decides nothing"
PASSED=1
say ""
say "second-place.sh: 19 of 19 passed"
