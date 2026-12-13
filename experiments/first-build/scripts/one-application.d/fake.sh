#!/usr/bin/env bash
# one-application.d/fake.sh, run by scripts/one-application.sh: the groups on one server and one fake node. One step group for
# each slice of the plan; each PASS line carries its slice's letter and the plan's words.
#
#   scripts/one-application.sh            # every slice's group this script has
#   scripts/one-application.sh X          # only the groups named
#   NEXTGEN=/path/to/nextgen scripts/one-application.sh   # a prebuilt binary; no vet, no build
#
# Groups that run on this machine use one server and one fake node (`nextgen fake run`). A step
# that needs a machine names its variable and prints SKIP with the step's name when it is not
# set. Groups so far:
#
#   X   one command says what is wrong: `nextgen problems` (decision 8). Fake node only.
#
# It needs bash 3.2 and no jq or curl, works in a fresh temporary directory kept on failure and
# removed on a pass, never touches a machine, and runs the server with the test hooks. No token
# is ever on a command line: each request has it in NEXTGEN_TOKEN. On any failure it prints the
# step and exits 1.
#
# What it relies on from nextgen, for X:
#   - `problems [--tenant T]`: one line for each open diagnosis in the tenant, oldest first,
#     "CODE KIND NAME, open since TIME: FIRST LINE; help: HELP", and exit 5; with none open, the
#     one line "no problems in T: no diagnosis is open" and exit 0; a tenant the token may not
#     read refused as `list` refuses it;
#   - `view workload NAME --tenant T --field diagnosis.code`, `--field outcome.state`;
#   - `list diagnosis --tenant T` and `get --id ID`;
#   - the fake node's behaviours needenv:V (R0102 until V is set), listen:P (R0105 while
#     another port is declared) and waitfor:W (R0107 while W is not ready).
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ALL="X"
WANT=${*:-$ALL}
for g in $WANT; do
	case " $ALL " in *" $g "*) ;; *)
		echo "usage: scripts/one-application.sh [$ALL]...: no group $g" >&2
		exit 2
		;;
	esac
done
wants() { case " $WANT " in *" $1 "*) return 0 ;; esac; return 1; }
say() { printf '%s\n' "$*"; }

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/one-application.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
NODE=fake-a SCALE=10
D=$WORK/main A=$WORK/fake TOK=$WORK/tokens
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0
step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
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
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
# as TOKEN WANT ARGS...: nextgen ARGS --dir D with TOKEN; output in OUT, exit code in CODE.
as() {
	local tok=$1 want=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
nx() { as "$TOKEN_owner" "$@"; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
# waitv SECS TENANT NAME FIELD WANT: until the workload view's field reads WANT.
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		nx 0 view workload "$3" --tenant "$2" --field "$4"
		got=$OUT
		[ "$got" = "$5" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$3 in $2: $4 is \"$got\" after $1 s, want \"$5\""
		sleep 0.2
	done
}
# put_json NAME JSON: writes JSON to $WORK/NAME.json and prints that path.
put_json() { printf '%s\n' "$2" >"$WORK/$1.json"; say "$WORK/$1.json"; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), groups: $WANT"

# The fake node's script: every group's workloads, by name. A workload not named behaves ok.
SCRIPT="x-env=needenv:DB_HOST,x-port=listen:9090,x-calls=waitfor:x-env,x-down=needenv:DB_HOST"

STEP=setup
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"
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
	--script "$SCRIPT" --time-scale "$SCALE" >>"$A.out" 2>&1 &
NPID=$!
say "server and fake node $NODE up; fake script $SCRIPT"

# ==== slice X: one command says what is wrong (begin) ====
# Tenant x-app holds four workloads: x-ok, which is fine, and three broken three ways: x-env
# exits on start until DB_HOST is set (R0102), x-port listens on 9090 where 8080 is declared
# (R0105), x-calls calls x-env, which is not ready (R0107). Tenant x-other holds x-down, broken
# like x-env. A reader's credential is scoped to x-app. X.1 and X.3 run while the three are
# broken; then the declarations are mended and X.2 runs with their diagnoses ended and kept.
if wants X; then
	step "X setup: two tenants, four broken workloads, a reader scoped to x-app"
	nx 0 apply -f "$(put_json x-tenants '{"changes":[{"op":"put","kind":"tenant","name":"x-app","fields":{"description":"made by scripts/one-application.sh"}},{"op":"put","kind":"tenant","name":"x-other","fields":{"description":"made by scripts/one-application.sh"}}]}')" --tenant root
	TOKEN_xreader=$("$BIN" token add --file "$TOK" --person x-reader --role reader --tenant x-app | tail -1)
	[ -n "$TOKEN_xreader" ] || fail "token add --role reader --tenant x-app printed no token"
	BB=docker.io/library/busybox:1.37
	wl() { # wl NAME PORT [EXTRA]: one workload's change
		printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","command":["sleep","3600"],"ready_within":"1s","ports":[{"port":%s}]%s}}' "$1" "$BB" "$2" "${3:-}"
	}
	nx 0 apply -f "$(put_json x-broken "{\"changes\":[$(wl x-ok 8080),$(wl x-env 8080),$(wl x-port 8080),$(wl x-calls 8081 ',"calls":["x-env"]')]}")" --tenant x-app
	nx 0 apply -f "$(put_json x-down "{\"changes\":[$(wl x-down 8080)]}")" --tenant x-other
	waitv 60 x-app x-ok outcome.state converged
	waitv 60 x-app x-env diagnosis.code R0102
	waitv 60 x-app x-port diagnosis.code R0105
	waitv 60 x-app x-calls diagnosis.code R0107
	waitv 60 x-other x-down diagnosis.code R0102
	say "x-ok converged; open: x-env R0102, x-port R0105, x-calls R0107 in x-app, x-down R0102 in x-other"

	step "X.1 three broken: three lines, exit 5"
	nx 5 problems --tenant x-app
	say "$OUT"
	P1=$OUT
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 3 ] || fail "problems printed $(say "$OUT" | wc -l | tr -d ' ') lines, want 3"
	TS='open since 20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]*Z: '
	for c in "R0102 workload x-env, $TS"'x-env exits on start: .*; help: the process ends before it is ready; its last output says why$' \
		"R0105 workload x-port, $TS"'x-port has run .* port \[?8080\]? does not accept connections; help: declare port .*9090.*, or make the process listen on .*8080' \
		"R0107 workload x-calls, $TS"'x-calls has run .* it calls x-env, which is not ready; help: .'; do
		say "$OUT" | grep -Eq "^$c" || fail "no line matches /^$c/"
	done
	has x-ok && fail "problems names x-ok, which is fine: $OUT"
	has x-down && fail "problems for x-app names x-down of x-other: $OUT"
	say "PASS X.1 with three workloads broken three ways, problems lists three lines, each with its code, its object, since when and its help, and exits 5"

	step "X.3 a reader scoped to x-app: its own tenant's, and another's refused as list is"
	as "$TOKEN_xreader" 5 problems --tenant x-app
	[ "$OUT" = "$P1" ] || fail "the reader's problems in x-app differ from the owner's: $OUT"
	as "$TOKEN_xreader" any list diagnosis --tenant x-other
	LC=$CODE LO=$OUT
	[ "$LC" != 0 ] || fail "the reader listed x-other's diagnoses: $LO"
	as "$TOKEN_xreader" any problems --tenant x-other
	[ "$CODE" = "$LC" ] && [ "$OUT" = "$LO" ] || fail "problems in x-other as the reader: exit $CODE \"$OUT\"; list refuses exit $LC \"$LO\""
	has x-down && fail "the refusal names x-down: $OUT"
	say "the reader in x-other: problems and list both exit $LC with: $OUT"
	nx 5 problems --tenant x-other
	say "$OUT" | grep -q '^R0102 workload x-down, open since ' || fail "the owner's problems in x-other: $OUT"
	say "the owner in x-other: $OUT"
	say "PASS X.3 a credential scoped to one tenant lists that tenant's and is refused another's, as every read is"

	step "X.2 the three mended: one line, exit 0, with their diagnoses ended and kept"
	nx 0 apply -f "$(put_json x-mended "{\"changes\":[$(wl x-env 8080 ',"env":{"DB_HOST":"db"}'),$(wl x-port 9090)]}")" --tenant x-app
	for w in x-env x-port x-calls; do waitv 60 x-app "$w" diagnosis.code ""; done
	nx 0 list diagnosis --tenant x-app
	ended=0
	for id in $(say "$OUT" | awk '{ print $2 }'); do
		nx 0 get --id "$id"
		say "$OUT" | grep -Eq '^ +[0-9]+ state +"ended"' && ended=$((ended + 1))
	done
	[ "$ended" -ge 3 ] || fail "the store keeps $ended ended diagnoses in x-app, want 3 or more"
	nx 0 problems --tenant x-app
	say "$OUT"
	[ "$OUT" = "no problems in root/x-app: no diagnosis is open" ] || fail "problems with nothing broken: $OUT"
	say "x-app keeps $ended ended diagnoses; problems prints none of them"
	say "PASS X.2 with nothing broken it prints one line and exits 0"
fi
# ==== slice X: one command says what is wrong (end) ====

PASSED=1
say ""
say "PASS one application: groups $WANT"
