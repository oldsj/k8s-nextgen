#!/usr/bin/env bash
# first-apply.sh: apply says whether it worked (plans/first-fifteen-minutes.md, slice 8,
# decisions 13 and 19). After the commit, apply reads each workload it wrote until the
# revision's outcome is decided or a diagnosis is open about it, and ends with the route's
# lines or with the diagnosis, its fix, the last lines the instance printed and the commands
# that show more. It waits when its standard output is a terminal, or with --wait or
# NEXTGEN_APPLY_WAIT=1; otherwise it returns at the commit, as before.
#
#   scripts/first-apply.sh
#
# It runs on this machine with one server and one fake node (`nextgen fake run`, time scale
# 10), whose behaviours stand in for an image that does not exist (fail), a process that exits
# on start (exit:1), a server on IPv4 only (listen4:8080) and one that is slow to be ready
# (late:60s). 8.7's mends is not ready for 3 s after each start (late:3s), and `fake exit`
# ends its first start before that. No machine, no VM. It needs bash 3.2 and python3 (for one
# pseudo-terminal); it prints a PASS line for each of 8.1 to 8.8 and on any failure prints the
# step and exits 1.
#
# What it relies on from nextgen:
#   - `apply` with --wait, --no-wait or NEXTGEN_APPLY_WAIT: "waiting for ...", "converged:
#     workload NAME rev R...", "route NAME:" and the route's lines, "converged: every outcome
#     of changeset C (N)"; on a diagnosis "not converged: workload NAME rev R has a diagnosis
#     open", the diagnosis's line, "help: ...", "the last lines the instance printed:", "its
#     output: nextgen logs workload NAME --tenant T"; on a signal "stopped by SIGINT while
#     waiting: changeset C stays committed at index I"; exit codes 0, 5, 130; past an exit on
#     start (8.7) "  workload NAME: exited on start, code N after S s, before it was ever ready
#     (R0102; failures in a row F); another start can mend that", then "  workload NAME: it
#     took N starts" or "  workload NAME still exits on start after its ready_within (D)";
#   - `fake exit --dir DIR --workload NAME --code 1`: the fake node's process for NAME exits now;
#   - `apply` with no arguments: the usage, naming the exit codes;
#   - `apply -f FILE --plan` (8.8): the output and exit of `plan -f FILE`, and no write;
#     beside --wait or --no-wait "--plan writes nothing, so there is nothing to wait for";
#     `status --field last`, `get workload NAME --field env`;
#   - `view workload NAME --field outcome.state`, `get workload NAME --field changeset`.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/first-apply.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
NODE=fake-a SCALE=10 T=first
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP="" PID="" NPID="" BGPID="" PASSED=0 OUT="" CODE=0
say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p
	for p in $BGPID $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
# nx WANT ARGS...: a client command as the owner against $D, with no terminal; output in OUT.
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
# workload NAME [EXTRA]: a changeset of one workload of tenant first that declares port 8080.
workload() {
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]%s}}]}' \
		"$1" "${2:-}" >"$WORK/$1.json"
	say "$WORK/$1.json"
}

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./internal/cli/ && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"

STEP=setup
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
	--script "page=ok,nopull=fail,quits=exit:1,v4only=listen4:8080,slow=late:60s,quiet=ok,tty=ok,mends=late:3s,crashes=exit:1" --time-scale "$SCALE" >>"$A.out" 2>&1 &
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/first-apply.sh"}}]}' "$T" >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
# A route needs a gateway and a domain that obtains certificates; the domain's DNS server and
# directory are addresses on this machine that nothing listens on (as scripts/controllers.sh).
nx 0 secret set dns --tenant root < <(printf '%s' "not-a-real-tsig-key")
nx 0 apply -f "$ROOT/examples/controllers/edge.json" --tenant root

step "8.1 a workload that starts"
cat >"$WORK/page.json" <<'EOF'
{"changes": [
  {"op": "put", "kind": "workload", "name": "page", "fields": {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 8080}]}},
  {"op": "put", "kind": "route", "name": "page", "fields": {"host": "page.home.example.com", "to": "page", "port": 8080, "who": "public", "gateway": "edge"}}]}
EOF
nx 0 apply -f "$WORK/page.json" --tenant "$T" --wait
APPLIED=$OUT
say "$OUT" | sed 's/^/  | /'
# The claim: when apply has returned 0, the store says the outcome converged, with no wait in
# between.
nx 0 view workload page --tenant "$T" --field outcome.state
[ "$OUT" = converged ] || fail "apply returned 0, and the view says the outcome is $OUT"
OUT=$APPLIED
need "+ workload page (new)" "the plan printed first"
need "waiting for workload page"
need "converged: workload page rev 1.1: ready for "
need "route page:"
need "served: https://page.home.example.com on 192.0.2.10 port 443"
need "converged: every outcome of changeset "
say "PASS 8.1 a workload that starts: apply ends with converged and the route's lines, and exits 0"

step "8.2 an image that does not exist"
nx 1 apply
need "5 when an outcome failed or a diagnosis is open" "the usage"
nx 5 apply -f "$(workload nopull)" --tenant "$T" --wait
say "$OUT" | sed 's/^/  | /'
need "not converged: workload nopull rev 1.1 has a diagnosis open"
need "error[R0101] nopull: image docker.io/library/busybox:1.37 cannot be pulled"
need "help: check the image's name and tag"
need "its output: nextgen logs workload nopull --tenant root/$T"
say "PASS 8.2 an image that does not exist: apply ends with R0101, its fix and the logs command, and exits with the code the usage names for an outcome that failed"

step "8.3 a process that exits on start"
nx 5 apply -f "$(workload quits)" --tenant "$T" --wait
say "$OUT" | sed 's/^/  | /'
need "error[R0102] quits exits on start: code 1"
need "the last lines the instance printed:"
say "$OUT" | grep -A3 'the last lines the instance printed:' | grep -q 'fatal: exiting with code 1' ||
	fail "the instance's last lines are not printed under their heading: $OUT"
say "PASS 8.3 a process that exits on start: apply ends with R0102 and the last lines the instance printed"

step "8.4 a server that listens on IPv4 only"
nx 5 apply -f "$(workload v4only)" --tenant "$T" --wait
say "$OUT" | sed 's/^/  | /'
need "error[R0110] v4only has run"
need "port 8080 accepts connections on IPv4 only"
need "help: listen on [::]:8080"
say "PASS 8.4 a server that listens on IPv4 only: apply ends with R0110 and names the port"

step "8.5 --no-wait, and no terminal"
nx 0 apply -f "$(workload quiet)" --tenant "$T" --no-wait
need "committed at index"
need "changeset "
lacks "waiting for" "apply --no-wait"
nx 0 view workload quiet --tenant "$T" --field outcome.state
[ "$OUT" = progressing ] || fail "apply --no-wait returned after the outcome was decided ($OUT): it did not return at the commit"
say "with --no-wait: committed and returned, the outcome still progressing"
# As every script calls it: no flag, no variable, standard output a pipe.
nx 0 apply -f "$(workload quiet ',"env":{"A":"1"}')" --tenant "$T"
lacks "waiting for" "apply with no terminal"
need "changeset " && need ", 1 outcome" "the count's word"
lacks "1 outcomes"
NEXTGEN_APPLY_WAIT=0 nx 0 apply -f "$(workload quiet ',"env":{"A":"2"}')" --tenant "$T"
lacks "waiting for" "apply with NEXTGEN_APPLY_WAIT=0"
say "with no terminal and with NEXTGEN_APPLY_WAIT=0: returned at the commit"
# A person at a terminal: the same command under a pseudo-terminal waits.
NEXTGEN_TOKEN=$TOKEN_owner python3 -I -c 'import pty, sys; sys.exit(pty.spawn(sys.argv[1:]) >> 8)' \
	"$BIN" apply -f "$(workload tty)" --tenant "$T" --dir "$D" >"$WORK/tty.out" 2>&1
CODE=$?
OUT=$(tr -d '\r' <"$WORK/tty.out")
[ "$CODE" = 0 ] || fail "apply on a terminal exited $CODE: $OUT"
need "waiting for workload tty" "apply on a terminal"
need "converged: workload tty rev 1.1" "apply on a terminal"
say "on a pseudo-terminal, with no flag: it waited and converged"
# Every script that was there before apply could wait calls it as before: none passes --wait
# or sets the variable. Scripts written since use --wait on purpose, as a person would, and are
# listed here: the second node's, one application's, the two that follow them, release 13's
# run on machines, and the scripts of the check of install --data.
since='^(scripts/(first-apply\.sh|second-[a-z]+\.sh|measure-app\.sh|oneapp/|one-application\.d/|release-13\.d/machines\.sh|two-tenants\.d/75-othernode\.sh)|verify/attack/icheck/)'
used=$(cd "$ROOT" && grep -rlE -- 'apply[^|;]*--wait\b|NEXTGEN_APPLY_WAIT' scripts verify | grep -vE "$since")
[ -z "$used" ] || fail "scripts older than the wait that pass --wait or set NEXTGEN_APPLY_WAIT: $used"
say "no script older than the wait passes --wait or sets NEXTGEN_APPLY_WAIT"
say "PASS 8.5 --no-wait returns at the commit; every script of the build passes as before"

step "8.6 apply interrupted during the wait"
workload slow ',"ready_within":"600s"' >/dev/null
NEXTGEN_TOKEN=$TOKEN_owner NEXTGEN_APPLY_WAIT=1 "$BIN" apply -f "$WORK/slow.json" --tenant "$T" --dir "$D" >"$WORK/slow.out" 2>&1 &
BGPID=$!
end=$((SECONDS + 30))
until grep -q 'workload slow: instance .*running, not ready' "$WORK/slow.out"; do
	[ "$SECONDS" -ge "$end" ] && fail "the wait for slow never showed it running: $(cat "$WORK/slow.out")"
	kill -0 "$BGPID" 2>/dev/null || fail "apply ended before it was interrupted: $(cat "$WORK/slow.out")"
	sleep 0.1
done
kill -INT "$BGPID"
wait "$BGPID"
CODE=$?
BGPID=""
OUT=$(cat "$WORK/slow.out")
say "$OUT" | sed 's/^/  | /'
[ "$CODE" = 130 ] || fail "apply interrupted exited $CODE, want 130: $OUT"
CS=$(say "$OUT" | sed -n 's/^changeset \([^,]*\),.*/\1/p')
[ -n "$CS" ] || fail "no changeset line: $OUT"
need "stopped by SIGINT while waiting: changeset $CS stays committed at index"
need "workload slow is still progressing: nextgen view workload slow --tenant root/$T"
nx 0 get workload slow --tenant "$T" --field changeset
[ "$OUT" = "$CS" ] || fail "workload slow's changeset is $OUT, want $CS"
nx 0 view workload slow --tenant "$T" --field outcome.state
[ "$OUT" = progressing ] || fail "slow's outcome is $OUT after the interrupt, want progressing"
say "PASS 8.6 apply interrupted during the wait leaves the changeset committed and says so"

step "8.7 a start that exits, and the next start ready"
# A server that starts before the database it needs answers exits once, is started again after
# its backoff, and is ready. mends is not ready for 3 s after each start; while its first start
# runs and is not ready, its process is made to exit (fake exit): R0102. Its second start is
# ready. The wait goes on past the exit, inside mends' ready_within, and ends converged.
workload mends ',"ready_within":"20s"' >/dev/null
NEXTGEN_TOKEN=$TOKEN_owner NEXTGEN_APPLY_WAIT=1 "$BIN" apply -f "$WORK/mends.json" --tenant "$T" --dir "$D" >"$WORK/mends.out" 2>&1 &
BGPID=$!
end=$((SECONDS + 30))
until grep -q 'workload mends: instance .*generation 1, placed: running, not ready' "$WORK/mends.out"; do
	[ "$SECONDS" -ge "$end" ] && fail "the wait for mends never showed its first start running: $(cat "$WORK/mends.out")"
	kill -0 "$BGPID" 2>/dev/null || fail "apply ended before mends' first start exited: $(cat "$WORK/mends.out")"
	sleep 0.1
done
"$BIN" fake exit --dir "$A" --workload mends --code 1 || fail "fake exit"
wait "$BGPID"
CODE=$?
BGPID=""
OUT=$(cat "$WORK/mends.out")
say "$OUT" | sed 's/^/  | /'
[ "$CODE" = 0 ] || fail "apply --wait through a start that exited and one that was ready exited $CODE, want 0: $OUT"
need "  workload mends: exited on start, code 1 after "
need "before it was ever ready (R0102; failures in a row 1); another start can mend that"
need "the wait goes on until its ready_within (20s) from its first start has passed"
need "converged: workload mends rev 1.1: ready for "
need "  workload mends: it took 2 starts: the ones before generation 2 exited on start, and generation 2 became ready inside its ready_within (20s)"
need "converged: every outcome of changeset "
lacks "not converged"
nx 0 view workload mends --tenant "$T" --field outcome.state
[ "$OUT" = converged ] || fail "apply returned 0 for mends, and the view says its outcome is $OUT"
say "one start exited and the next was ready: apply --wait said so, went on, and ended converged with exit 0"
# Every start exits: the wait goes on until ready_within has passed, then ends 5 with R0102.
workload crashes ',"ready_within":"4s"' >/dev/null
t0=$SECONDS
nx 5 apply -f "$WORK/crashes.json" --tenant "$T" --wait
el=$((SECONDS - t0))
say "$OUT" | sed 's/^/  | /'
need "  workload crashes: exited on start, code 1 after "
need "not converged: workload crashes rev 1.1 has a diagnosis open"
need "  workload crashes still exits on start after its ready_within (4s), counted from its first start"
need "error[R0102] crashes exits on start: code 1"
need "help: the process ends before it is ready"
[ "$el" -ge 4 ] || fail "apply --wait ended after $el s, before crashes' ready_within of 4 s had passed"
say "every start exited: apply --wait ended 5 with R0102 after $el s, past the ready_within of 4 s"
say "PASS 8.7 a start that exits on start is waited past inside ready_within: the next start ready ends converged with exit 0; every start exiting ends 5 with R0102 once ready_within has passed"

step "8.8 apply --plan writes nothing"
# A change seen before it is made: apply --plan prints what plan -f prints with the same
# arguments, exits as it does, and leaves the store's index where it was. One change that plans
# clean and one that is rejected; then --wait and --no-wait beside --plan are refused.
nx 0 get workload quiet --tenant "$T" --field env
ENV0=$OUT
workload quiet ',"env":{"A":"3"}' >/dev/null
for want in 0 2; do
	[ "$want" = 2 ] && workload quiet ',"no_such_field":1' >/dev/null
	nx 0 status --field last
	I0=$OUT
	nx "$want" plan -f "$WORK/quiet.json" --tenant "$T"
	PLANNED=$OUT
	nx any apply -f "$WORK/quiet.json" --tenant "$T" --plan
	APPLIED=$OUT APPLIEDCODE=$CODE
	nx 0 status --field last
	[ "$OUT" = "$I0" ] || fail "apply --plan moved the store's index from $I0 to $OUT; it printed: $APPLIED"
	OUT=$APPLIED
	[ "$APPLIEDCODE" = "$want" ] || fail "apply --plan exited $APPLIEDCODE where plan -f exited $want: $OUT"
	[ "$OUT" = "$PLANNED" ] || fail "apply --plan printed what plan -f did not: plan -f printed: $PLANNED; apply --plan printed: $OUT"
	say "exit $want: apply --plan printed what plan -f printed, and the index stayed at $I0:"
	say "$OUT" | sed 's/^/  | /'
done
nx 0 get workload quiet --tenant "$T" --field env
[ "$OUT" = "$ENV0" ] || fail "workload quiet's env is $OUT after apply --plan, want $ENV0"
for f in --wait --no-wait; do
	nx 1 apply -f "$WORK/quiet.json" --tenant "$T" --plan $f
	need "--plan writes nothing, so there is nothing to wait for" "apply --plan $f"
done
say "with --wait or with --no-wait: refused, and the refusal says why"
say "PASS 8.8 apply --plan prints what plan -f prints and exits as it does, writes nothing, and refuses --wait and --no-wait"

PASSED=1
say ""
say "first-apply.sh: 8.1 to 8.8 passed"
