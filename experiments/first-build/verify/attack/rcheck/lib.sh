#!/usr/bin/env bash
# lib.sh: helpers for the rcheck attacks on release 12's slice R (replace now when declared).
# Adapted from scripts/second-place.sh: a server at time scale 10 (Expiry 3 s, grace 6.5 s)
# with the test hooks, fake nodes a, b and c, a tenant sp. Source it, then call init NAME.
# NEXTGEN names the binary under test; WORKDIR a folder outside the tree, where each run
# keeps its work in run-NAME.
set -u
BIN=${NEXTGEN:?set NEXTGEN to the binary under test}
WORKDIR=${WORKDIR:?set WORKDIR to a folder outside the tree for the runs}
SCALE=10
OUT="" CODE=0 PID="" APID="" BPID="" CPID=""
IMG=docker.io/library/busybox:1.37
SCRIPT=${SCRIPT:-"j=exit:0,bo=exit:1"}
say() { printf '%s\n' "$*"; }
note() { printf '  %s\n' "$*"; }
die() { say "STOP: $*" >&2; exit 1; }

init() {
	WORK=$WORKDIR/run-$1
	rm -rf "$WORK"
	mkdir -p "$WORK/main" "$WORK/a" "$WORK/b" "$WORK/c"
	D=$WORK/main TOK=$WORK/tokens
	export NEXTGEN_READ_CHECK=$WORK/read-check
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	TOKEN_a=$("$BIN" token add --file "$TOK" --node a | tail -1)
	TOKEN_b=$("$BIN" token add --file "$TOK" --node b | tail -1)
	TOKEN_c=$("$BIN" token add --file "$TOK" --node c | tail -1)
	trap cleanup EXIT
}
cleanup() {
	local p
	for p in $APID $BPID $CPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
}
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
# nx ARGS...: nextgen ARGS with the owner's token; OUT and CODE are set, nothing fails.
nx() { bounded 30 env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" "$@" --dir "$D"; }
# vf W F [TENANT]: a view field.
vf() { nx view workload "$1" --tenant "${3:-sp}" --field "$2"; say "$OUT"; }
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && { say "  TIMEOUT: $2 $3 is \"$got\" after $1 s, want \"$4\""; return 1; }
		sleep 0.1
	done
}
last() { nx status --field last; say "$OUT"; }
server() {
	local i=0
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 nice -n 19 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
	PID=$!
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || die "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && die "server not ready"
		sleep 0.1
	done
	URL="http://$(cat "$D/nextgen.addr")"
}
stopserver() { kill -TERM "$PID"; wait "$PID"; PID=""; }
killserver() { kill -9 "$PID"; wait "$PID" 2>/dev/null; PID=""; }
# fakenode N [ARGS...]
fakenode() {
	local n=$1 tok
	shift
	eval "tok=\$TOKEN_$n"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$tok" nice -n 19 "$BIN" fake run --server "$URL" --node "$n" --dir "$WORK/$n" --script "$SCRIPT" --time-scale "$SCALE" "$@" >>"$WORK/$n.log" 2>&1 &
	case $n in a) APID=$! ;; b) BPID=$! ;; c) CPID=$! ;; esac
}
stopnode() {
	local p
	case $1 in a) p=$APID APID="" ;; b) p=$BPID BPID="" ;; c) p=$CPID CPID="" ;; esac
	[ -n "$p" ] || return 0
	kill -9 "$p" 2>/dev/null
	wait "$p" 2>/dev/null
}
session() {
	local end=$((SECONDS + 20))
	while :; do
		nx node "$1" --field session
		[ "$CODE" = 0 ] && [ -n "$OUT" ] && return 0
		[ "$SECONDS" -ge "$end" ] && die "node $1 has no session after 20 s"
		sleep 0.1
	done
}
nosession() {
	local end=$((SECONDS + 30))
	until nx node "$1" --field session && [ "$CODE" = 0 ] && [ -z "$OUT" ]; do
		[ "$SECONDS" -ge "$end" ] && die "node $1 still has a session"
		sleep 0.1
	done
}
tenant() {
	printf '{"changes":[{"op":"put","kind":"tenant","name":"sp","fields":{"description":"rcheck"}}]}' >"$WORK/tenant.json"
	nx apply -f "$WORK/tenant.json" --tenant root
	[ "$CODE" = 0 ] || die "tenant: $OUT"
}
# wl NAME FIELDS: write NAME.json for one workload put; ap FILE: apply it in sp.
wl() { printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s"%s}}]}' "$1" "$IMG" "$2" >"$WORK/$1.json"; }
ap() { nx apply -f "$1" --tenant sp; }
# put NAME FIELDS: apply and wait until placed or done.
put() {
	wl "$1" "$2"
	ap "$WORK/$1.json"
	[ "$CODE" = 0 ] || die "put $1: $OUT"
	local end=$((SECONDS + 30)) st
	while :; do
		st=$(vf "$1" instance.state)
		case $st in placed | done | backoff) return 0 ;; esac
		[ "$SECONDS" -ge "$end" ] && die "$1 is \"$st\" 30 s after its apply"
		sleep 0.1
	done
}
# where W: node/generation/state of W's instance.
where() { say "$(vf "$1" instance.node)/g$(vf "$1" instance.generation)/$(vf "$1" instance.state)"; }
# idec FROM: controller:instances' decisions from FROM, cut.
idec() { nx decisions --from "$1" --controller controller:instances; say "$OUT" | cut -c1-"${2:-230}"; }
ddec() { nx decisions --from "$1" --controller controller:diagnoses; say "$OUT" | cut -c1-"${2:-200}"; }
start2() { server; fakenode a; fakenode b; session a; session b; tenant; }
# start1: the server, node a alone and the tenant: every workload put now goes to a. Then startb.
start1() { server; fakenode a; session a; tenant; }
startb() { fakenode b "$@"; session b; }
