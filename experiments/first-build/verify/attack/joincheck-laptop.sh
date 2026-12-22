#!/usr/bin/env bash
# joincheck-laptop.sh: an independent check of slice J (plans/second-node.md), items 1 to 3, on
# the laptop with a control plane on 127.0.0.1 (TLS on a free port, time scale 10) and fake nodes.
# It drives the binary from outside, as scripts/second-join.sh does, and prints no token.
#
#   verify/attack/joincheck-laptop.sh BIN WORKDIR
#
# 1  before enrolment, a copy of node-2's file: every API route with its token, plain and TLS;
#    the node route naming another node; a person's token on the node route
# 2  two fake nodes race with one file, three times: one welcomed, one key recorded, the loser
#    refused (S0101 while the winner is live, S0111 once it has gone)
# 3  after enrolment, a copy and a new key, within the hour and past it: S0111, key unchanged;
#    the takeover a new file for a silent node allows, the old agent's return, and the old copy
set -u
BIN=${1:?usage: joincheck-laptop.sh BIN WORKDIR}
W=${2:?usage: joincheck-laptop.sh BIN WORKDIR}
mkdir -p "$W"
say() { printf '%s\n' "$*"; }
PIDS=""
cleanup() {
	local p
	for p in $PIDS; do kill -CONT "$p" 2>/dev/null; kill -TERM "$p" 2>/dev/null; done
	for p in $PIDS; do wait "$p" 2>/dev/null; done
}
trap cleanup EXIT
tokenof() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["token"])' "$1"; }
TOK=$W/tokens D=$W/cp
OWNER=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.key" --listen-tls 127.0.0.1:0 --time-scale 10 >>"$D.out" 2>>"$D.err" &
SPID=$!
PIDS="$PIDS $SPID"
for _ in $(seq 300); do [ -s "$D/nextgen.addr" ] && [ -s "$D/nextgen.tls-addr" ] && break; sleep 0.1; done
ADDR=$(cat "$D/nextgen.addr") TADDR=$(cat "$D/nextgen.tls-addr")
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.key")
ownerdo() { NEXTGEN_TOKEN=$OWNER "$BIN" "$@" --dir "$D" 2>&1; }
cred() { "$BIN" token add --file "$TOK" --node "$1" --expires "$2" --out "$W/$3" --server "https://$TADDR" --authority "$PIN" >/dev/null 2>&1 || say "token add $1 failed"; }
fake() { # fake NODE DIR CRED: pid in FPID
	mkdir -p "$2"
	NEXTGEN_TOKEN=$(tokenof "$3") "$BIN" fake run --server "https://$TADDR" --authority "$PIN" --node "$1" --dir "$2" --time-scale 10 >>"$2/log" 2>&1 &
	FPID=$!
	PIDS="$PIDS $FPID"
}
count() { local c; c=$(grep -c "^$2" "$1/log" 2>/dev/null); echo "${c:-0}"; }
waitlog() { local i=0; while [ "$(count "$2" "$4")" -lt "$3" ]; do i=$((i + 1)); [ $i -gt $(($1 * 10)) ] && return 1; sleep 0.1; done; }
stopf() { kill -CONT "$1" 2>/dev/null; kill -TERM "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
key() { ownerdo node "$1" --field key; }

# The first machine's own node, and something to read: a tenant and a secret.
"$BIN" token add --file "$TOK" --node node-1 --out "$W/node-1.cred" --server "https://$TADDR" --authority "$PIN" >/dev/null
fake node-1 "$W/f1" "$W/node-1.cred"; P1=$FPID
waitlog 10 "$W/f1" 1 welcomed || say "node-1 not welcomed"
printf 'joincheck-marker-value' | NEXTGEN_TOKEN=$OWNER "$BIN" secret set s1 v=- --tenant root --server "http://$ADDR" >/dev/null 2>&1 || say "(no secret set: $(printf x | NEXTGEN_TOKEN=$OWNER "$BIN" secret set s1 v=- --tenant root --server "http://$ADDR" 2>&1 | tail -1))"

say "== 1. before enrolment: what a copy of node-2's file opens"
cred node-2 1h node-2.cred
T2=$(tokenof "$W/node-2.cred")
api() { # api METHOD PATH [BODY]: status and the first words of the answer, plain then TLS
	local m=$1 p=$2 b=${3:-} s1 s2 o1 o2
	o1=$(curl -s -o "$W/body" -w '%{http_code}' -X "$m" -H "Authorization: Bearer $T2" ${b:+-d "$b"} "http://$ADDR$p")
	s1=$(head -c 110 "$W/body" | tr '\n' ' ')
	o2=$(curl -s --cacert "$D/authority.pem" -o "$W/body2" -w '%{http_code}' -X "$m" -H "Authorization: Bearer $T2" ${b:+-d "$b"} "https://$TADDR$p" 2>/dev/null)
	s2=$(head -c 60 "$W/body2" | tr '\n' ' ')
	grep -qF "joincheck-marker-value" "$W/body" "$W/body2" && s1="MARKER SEEN $s1"
	say "  $m $p: plain $o1, tls $o2: $s1"
}
for p in "/v1/objects?kind=node_session" "/v1/objects?kind=secret" "/v1/object?kind=tenant&name=root" "/v1/kinds" \
	"/v1/history?id=x" "/v1/referrers?id=x" "/v1/usage" "/v1/diff" "/v1/changesets" "/v1/decisions?from=0" "/v1/status" \
	"/v1/view/volume?name=x" "/v1/controllers" "/v1/what-if?node=node-1&what=silent" "/v1/check/outcomes" \
	"/v1/secret/show?tenant=root&name=s1" "/v1/secret/list?tenant=root" "/v1/sign-in/list" "/v1/node?name=node-1" \
	"/v1/node?name=node-2" "/v1/view?tenant=root" "/v1/explain?tenant=root" "/v1/logs?tenant=root&workload=x" "/v1/subscribe?from=0"; do
	api GET "$p"
done
for p in /v1/plan /v1/apply /v1/approve /v1/secret/plan /v1/secret/apply /v1/secret/reveal /v1/secret/adopt/plan \
	/v1/sign-in/admit /v1/sign-in/end /v1/node/remove /v1/volume/replace /v1/snapshot /v1/restore/live /v1/audit /v1/test/hold; do
	api POST "$p" '{}'
done
say "  node route, node-2's token naming node-1:"
fake node-1 "$W/f1x" "$W/node-2.cred"; Px=$FPID
waitlog 6 "$W/f1x" 1 refused; sleep 1; stopf "$Px"
say "    $(grep -m1 '^refused' "$W/f1x/log" | cut -c1-140); welcomed $(count "$W/f1x" welcomed)"
say "  node route, node-2's token naming node-3 (no such node):"
fake node-3 "$W/f3x" "$W/node-2.cred"; Px=$FPID
waitlog 6 "$W/f3x" 1 refused; sleep 1; stopf "$Px"
say "    $(grep -m1 '^refused' "$W/f3x/log" | cut -c1-140); welcomed $(count "$W/f3x" welcomed)"
say "  node route, the owner's token naming node-2:"
mkdir -p "$W/fo"; NEXTGEN_TOKEN=$OWNER "$BIN" fake run --server "https://$TADDR" --authority "$PIN" --node node-2 --dir "$W/fo" --time-scale 10 >>"$W/fo/log" 2>&1 &
Px=$!; PIDS="$PIDS $Px"; sleep 3; stopf "$Px"
say "    $(tail -2 "$W/fo/log" | tr '\n' '|' | cut -c1-200); welcomed $(count "$W/fo" welcomed)"
say "  node-2 after all that: key '$(key node-2)'"

say "== 2. two machines race with one file, three times"
for n in node-5 node-6 node-7; do
	cred "$n" 1h "$n.cred"
	mkdir -p "$W/$n-a" "$W/$n-b"
	fake "$n" "$W/$n-a" "$W/$n.cred"; PA=$FPID
	fake "$n" "$W/$n-b" "$W/$n.cred"; PB=$FPID
	sleep 4
	wa=$(count "$W/$n-a" welcomed) wb=$(count "$W/$n-b" welcomed)
	k=$(key "$n")
	ra=$(grep -m1 -o '^refused S01[0-9]*' "$W/$n-a/log") rb=$(grep -m1 -o '^refused S01[0-9]*' "$W/$n-b/log")
	say "  $n: a welcomed $wa (${ra:-no refusal}), b welcomed $wb (${rb:-no refusal}); recorded key $k"
	sess=$(ownerdo node "$n" --field incarnation)
	say "    incarnation recorded $sess; joined decisions: $(grep -c "node $n joined" "$D.out")"
	if [ "$n" = node-5 ]; then
		# the winner goes away; the loser goes on: S0111, never welcomed, the key the winner's
		if [ "$wa" -ge 1 ]; then W1=$PA L=$W/$n-b; else W1=$PB L=$W/$n-a; fi
		kill -STOP "$W1"
		sleep 8
		say "    winner stopped 8 s: loser welcomed $(count "$L" welcomed), S0101 $(count "$L" 'refused S0101'), S0111 $(count "$L" 'refused S0111'); key now $(key "$n")"
		kill -CONT "$W1"
	fi
	stopf "$PA"; stopf "$PB"
done

say "== 3a. after enrolment, within the hour: a copy of node-2's file with a new key, the agent away"
fake node-2 "$W/f2" "$W/node-2.cred"; P2=$FPID
waitlog 10 "$W/f2" 1 welcomed || say "  node-2 not welcomed"
K2=$(key node-2); say "  node-2 enrolled, key $K2"
kill -STOP "$P2"; sleep 6
fake node-2 "$W/f2y" "$W/node-2.cred"; Py=$FPID
sleep 8; stopf "$Py"
say "  copy with a new key, agent away 6 s+ (expiry 3 s at scale 10): welcomed $(count "$W/f2y" welcomed), S0101 $(count "$W/f2y" 'refused S0101'), S0111 $(count "$W/f2y" 'refused S0111'); key now $(key node-2)"
say "    $(grep -m1 '^refused S0111' "$W/f2y/log" | sed 's/sha256:[0-9a-f]*/sha256:../g' | cut -c1-200)"

say "== 3b. past the enrol-by time: a copy with a new key, the agent away"
cred node-8 6s node-8.cred
fake node-8 "$W/f8" "$W/node-8.cred"; P8=$FPID
waitlog 6 "$W/f8" 1 welcomed || say "  node-8 not welcomed"
K8=$(key node-8); sleep 7
kill -STOP "$P8"; sleep 5
fake node-8 "$W/f8y" "$W/node-8.cred"; Py=$FPID
sleep 6; stopf "$Py"
say "  node-8 past its time, agent away: new key welcomed $(count "$W/f8y" welcomed), S0111 $(count "$W/f8y" 'refused S0111'), A0100 in server $(grep -c 'node node-8: refused before' "$D.out"); key same: $([ "$(key node-8)" = "$K8" ] && echo yes || echo NO)"
kill -CONT "$P8"; sleep 3
say "  node-8's own agent back past its time: welcomed $(count "$W/f8" welcomed) times in all"
stopf "$P8"

say "== 3c. the takeover: a new file for silent node-2 (as install node writes), a new machine, the old agent's return"
# node-2's agent is still stopped (SIGSTOP above): silent.
say "  node-2 session field: '$(ownerdo node node-2 --field session)'"
cred node-2 1h node-2-take.cred
fake node-2 "$W/f2c" "$W/node-2-take.cred"; PC=$FPID
waitlog 10 "$W/f2c" 1 welcomed && say "  new machine with the takeover file: welcomed; key changed: $([ "$(key node-2)" != "$K2" ] && echo yes || echo no)"
KC=$(key node-2)
kill -CONT "$P2"; sleep 5
say "  old agent back: $(grep -m1 '^refused' "$W/f2/log" | cut -c1-120); old process alive: $(kill -0 "$P2" 2>/dev/null && echo yes || echo no); key still the new one: $([ "$(key node-2)" = "$KC" ] && echo yes || echo NO)"
say "  old agent's last lines: $(tail -2 "$W/f2/log" | tr '\n' '|' | cut -c1-200)"
stopf "$P2"
kill -STOP "$PC"; sleep 6
fake node-2 "$W/f2z" "$W/node-2.cred"; Pz=$FPID
sleep 6; stopf "$Pz"
say "  the first file's copy, new key, new machine away: welcomed $(count "$W/f2z" welcomed), S0111 $(count "$W/f2z" 'refused S0111'); key same: $([ "$(key node-2)" = "$KC" ] && echo yes || echo NO)"
fake node-2 "$W/f2w" "$W/node-2-take.cred"; Pw=$FPID
sleep 6; stopf "$Pw"
say "  the takeover file's copy, another new key, new machine away: welcomed $(count "$W/f2w" welcomed), S0111 $(count "$W/f2w" 'refused S0111'); key same: $([ "$(key node-2)" = "$KC" ] && echo yes || echo NO)"
kill -CONT "$PC"; stopf "$PC"

say "== 3d. a takeover file made, the old agent returns before it is used, then goes silent again"
cred node-9 1h node-9.cred
fake node-9 "$W/f9" "$W/node-9.cred"; P9=$FPID
waitlog 10 "$W/f9" 1 welcomed; K9=$(key node-9)
kill -STOP "$P9"; sleep 5
cred node-9 1h node-9-take.cred
kill -CONT "$P9"; sleep 4
say "  old agent back: welcomed $(count "$W/f9" welcomed) times"
kill -STOP "$P9"; sleep 5
fake node-9 "$W/f9t" "$W/node-9-take.cred"; Pt=$FPID
sleep 6; stopf "$Pt"
say "  the takeover file used after the old agent came back and went: welcomed $(count "$W/f9t" welcomed), S0111 $(count "$W/f9t" 'refused S0111'); key same: $([ "$(key node-9)" = "$K9" ] && echo yes || echo NO)"
stopf "$P9"

say "== token in logs: the server's output and every fake's log"
n=0
for f in "$D.out" "$D.err" "$W"/*/log; do
	for c in "$W"/*.cred; do
		t=$(tokenof "$c")
		grep -qF "$t" "$f" && { say "  TOKEN of $(basename "$c") SEEN in $f"; n=$((n + 1)); }
	done
done
say "  token found in $n log files"
stopf "$P1"
kill -TERM "$SPID"; wait "$SPID" 2>/dev/null
say "done"
