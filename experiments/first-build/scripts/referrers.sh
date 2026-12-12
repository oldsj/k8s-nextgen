#!/usr/bin/env bash
# What refers to an object (plans/referrers.md): row 4 of the feature table,
# "A delete that would leave a dangling reference is refused, and one command
# lists what depends on an object", shown end to end on a fresh store with a
# fake node. It needs bash 3.2 and no jq or curl, works in a fresh temporary
# directory, prints each step's result, and on any failure prints the step and
# exits 1.
#
#   scripts/referrers.sh
#   NEXTGEN=/path/to/nextgen scripts/referrers.sh   # a prebuilt binary
#   STEPS="1 2" scripts/referrers.sh                # only these steps (default: 1 2 3 4 5 6)
#
# Steps 2 to 5 rely on step 1's objects, and 4 and 5 on the step before.
#
# In tenant root/demo, workload api has three referrers of three kinds:
# workload web calls it, route api goes to it, and check c1, of a kind the
# tenant declared, names it. The fake node runs api and web.
#
# What the script relies on from nextgen, beyond scripts/controllers.sh's list:
#   - `referrers KIND NAME --tenant T` and `referrers --id ID` print
#     "read at index I", then "KIND NAME ID in TENANT (STATE)", then
#     "no referrers", "1 referrer" or "N referrers", then one line per
#     referrer: "  KIND NAME ID in TENANT (STATE), through FIELD[POS]: refuses a
#     delete" for a live one, ": a kept reference; a delete waits for it" for a
#     retiring one. A truncated page adds "truncated: this page shows N of M
#     referrers; the next page: --after KEY" and "each page is its own read,
#     at the index on its first line: ...". The decisions that hold the object
#     follow "decisions that belong to it and hold it; not references: ...", one
#     per line: "  KIND NAME ID: WHY".
#   - `referrers ... --json` prints the reply indented by two spaces: top-level
#     keys "object", "index", "total", "referrers", "decisions", "truncated" and
#     "next"; each referrer's "id" and "effect" ("refuses" or "waits") at six
#     spaces.
#   - a token whose line holds below the root gets "error[H0101] not found: ..."
#     for an object it may not read, as for one that does not exist.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
X=$ROOT/examples/referrers
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/referrers.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEPS=${STEPS:-"1 2 3 4 5 6"}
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
	say "FAIL: a nested read of the store, by call site:" >&2
	sort -u "$NEXTGEN_READ_CHECK" >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup() {
	if [ -n "$FPID" ]; then
		kill -CONT "$FPID" 2>/dev/null
		kill -9 "$FPID" 2>/dev/null
		wait "$FPID" 2>/dev/null
	fi
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start DIR: start a server with the test hooks on, at the script's time scale,
# on a port it picks, and wait until it is ready.
start() {
	local dir=$1 i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" --time-scale "$SCALE" >>"$dir.out" 2>>"$dir.err" &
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
# fake: run the fake node against the server; every workload runs, api listens.
fake() {
	mkdir -p "$WORK/fake"
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$WORK/fake" --script "api=listen:8080" --time-scale "$SCALE" >>"$WORK/fake/log" 2>&1 &
	FPID=$!
}

# nt TOKEN WANT ARGS...: run a client command against $D with TOKEN. Its output
# is in $OUT. Fails unless it exits WANT ("any" takes every exit code). nx is nt
# with the owner's token.
OUT=""
CODE=0
nt() {
	local tok=$1 want=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT"
	fi
}
nx() { nt "$TOKEN_owner" "$@"; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
at() {
	nx 0 apply -f "$1" --tenant "$2"
	need committed "$1"
}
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
# untiltok SECONDS TOKEN ARGS...: run a client command with TOKEN until it exits 0.
untiltok() {
	local n=$(($1 * 10)) tok=$2
	shift 2
	until nt "$tok" any "$@" && [ "$CODE" = 0 ]; do
		n=$((n - 1))
		[ $n -le 0 ] && fail "nextgen $* did not succeed in time: $OUT"
		sleep 0.1
	done
}
id() { nx 0 get "$1" "$2" --tenant "$3" --field id; say "$OUT"; }
state() { nx 0 get --id "$1" --field state; say "$OUT"; }
# body: $OUT without its first line, the read's index.
body() { say "$OUT" | sed 1d; }
# rlines: the referrer lines of a text reply in $OUT.
rlines() { say "$OUT" | grep -E '^  [a-z_]+ [^ ]+ [0-9a-f-]{36} in root[^ ]* \((live|retiring)\), through ' || true; }
# jids: the referrers' identities in a --json reply in $OUT, one per line.
jids() { say "$OUT" | sed -n '/^  "referrers": \[/,/^  \]/p' | sed -n 's/^      "id": "\([0-9a-f-]*\)",$/\1/p'; }
jeffects() { say "$OUT" | sed -n '/^  "referrers": \[/,/^  \]/p' | sed -n 's/^      "effect": "\([a-z]*\)",$/\1/p'; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
[ -n "$TOKEN_owner" ] || fail "token add printed no token"
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_node" ] || fail "token add --node $NODE printed no token"

# The objects every step uses.
STEP="setup"
start "$D"
at "$X/tenants.json" root
at "$X/kind-check.json" demo
# A route needs a domain that obtains certificates. This one's DNS server and
# certificate directory are addresses on this machine that nothing listens on.
nx 0 secret set dns --tenant root < <(printf '%s' "not-a-real-tsig-key")
at "$X/edge.json" root
at "$X/api.json" demo
# A secret of root/demo: a token of root/demo reads no secret object, by name or
# by identity (step 3).
nx 0 secret set key --tenant demo < <(printf '%s' "not-a-real-key")
fake
waitfor 30 converged view workload api --tenant demo --field outcome.state
waitfor 30 converged view workload web --tenant demo --field outcome.state
API=$(id workload api demo)
WEB=$(id workload web demo)
RT=$(id route api demo)
C1=$(id check c1 demo)
EDGE=$(id gateway edge root)
SEC=$(id secret key demo)
say "api $API; its referrers: workload web $WEB, route api $RT, check c1 $C1"
# Two tokens below the root, added once their tenants exist: the server reads
# the token file again within a second and writes their grants.
TOKEN_demo=$("$BIN" token add --file "$TOK" --person dora --role admin --tenant demo | tail -1) || fail "token add dora"
TOKEN_other=$("$BIN" token add --file "$TOK" --person otto --role admin --tenant other | tail -1) || fail "token add otto"
untiltok 20 "$TOKEN_demo" get workload api --tenant demo --field id
untiltok 20 "$TOKEN_other" list workload --tenant other

if wants 1; then
	step "1. One command lists what refers to api"
	nx 0 referrers workload api --tenant demo
	say "$OUT"
	TEXT_NAME=$(body)
	need "workload api $API in root/demo (live)" "referrers api"
	need "3 referrers" "referrers api"
	need "  workload web $WEB in root/demo (live), through calls[0]: refuses a delete" "referrers api"
	need "  route api $RT in root/demo (live), through to[0]: refuses a delete" "referrers api"
	need "  check c1 $C1 in root/demo (live), through target[0]: refuses a delete" "referrers api"
	[ "$(rlines | wc -l | tr -d ' ')" = 3 ] || fail "referrers api lists other than 3 referrers: $OUT"
	has truncated && fail "referrers api says it truncated: $OUT"
	need "decisions that belong to it and hold it; not references" "referrers api"
	say "$OUT" | grep -Eq '^  instance api/0 [0-9a-f-]{36}: ' || fail "referrers api does not list its instance apart, as a decision: $OUT"
	say "1. referrers workload api: exactly web (calls[0]), route api (to[0]) and check c1 (target[0]), each refusing a delete; instance api/0 apart, as a decision"
	say "PASS 1.1"

	nx 0 referrers --id "$API"
	[ "$(body)" = "$TEXT_NAME" ] || fail "by identity and by name differ: by name: $TEXT_NAME; by identity: $(body)"
	say "2. referrers --id $API: the same lines as by name"
	say "PASS 1.2"

	nx 0 referrers workload api --tenant demo --json
	J=$(jids | sort | tr '\n' ' ')
	W=$(printf '%s\n' "$WEB" "$RT" "$C1" | sort | tr '\n' ' ')
	[ "$J" = "$W" ] || fail "the JSON's referrers are $J, want $W: $OUT"
	[ "$(jeffects | sort -u)" = refuses ] || fail "the JSON's effects are not all refuses: $(jeffects)"
	need '"total": 3,' "referrers --json"
	need '"truncated": false' "referrers --json"
	say "3. referrers --json, read by sed: the same three identities, each \"effect\": \"refuses\", total 3, not truncated"
	say "PASS 1.3"
	nested_reads
	say "PASS 1"
fi

if wants 2; then
	step "2. A delete of api is refused, naming what the command listed"
	nx 2 delete workload api --tenant demo
	need "error[P0301]" "delete workload api"
	need "workload web $WEB depends on it through calls[0]" "delete workload api"
	need "route api $RT depends on it through to[0]" "delete workload api"
	need "check c1 $C1 depends on it through target[0]" "delete workload api"
	[ "$(say "$OUT" | grep -c 'depends on it')" = 3 ] || fail "the refusal names other than 3 referrers: $OUT"
	[ "$(state "$API")" = live ] || fail "api is $(state "$API") after a refused delete"
	say "1. delete workload api: exit 2, P0301 naming web, route api and c1 by identity and field, as referrers listed them; api is live"
	say "PASS 2"
fi

if wants 3; then
	step "3. What a token of each tenant reads"
	nx 0 referrers gateway edge --tenant root
	need "gateway edge $EDGE in root (live)" "referrers gateway edge"
	need "  route api $RT in root/demo (live), through gateway[0]: refuses a delete" "referrers gateway edge"
	say "1. the owner: gateway edge in root lists route api in root/demo, with its tenant"
	nx 0 referrers workload api --tenant demo
	TEXT_NAME=$(body)
	nt "$TOKEN_demo" 0 referrers workload api --tenant demo
	[ "$(body)" = "$TEXT_NAME" ] || fail "root/demo's token reads other than the owner: $(body); the owner: $TEXT_NAME"
	say "2. a token of root/demo: the owner's answer for api"
	nt "$TOKEN_other" 1 referrers workload nosuch --tenant demo
	MISS=$OUT
	need "error[H0101]" "a missing name, from root/other"
	nt "$TOKEN_other" 1 referrers workload api --tenant demo
	[ "$OUT" = "$MISS" ] || fail "root/other reads api otherwise than a missing name: $OUT; missing: $MISS"
	nt "$TOKEN_other" 1 referrers --id "$API"
	A1=$OUT
	nt "$TOKEN_other" 1 referrers --id "$("$BIN" id)"
	[ "$A1" = "$OUT" ] || fail "root/other reads api's identity otherwise than a new identity: $A1; new: $OUT"
	[ "$A1" = "$MISS" ] || fail "by identity and by name, root/other gets two answers: $A1; $MISS"
	nt "$TOKEN_demo" 1 referrers gateway edge --tenant root
	[ "$OUT" = "$MISS" ] || fail "root/demo reads the root's gateway otherwise than a missing name: $OUT"
	say "3. a token of root/other, for api by name and by identity, and root/demo's for the root's gateway: \"$MISS\", as for a missing name"
	nx 0 referrers --id "$SEC"
	need "secret key $SEC in root/demo (live)" "the owner's referrers of secret key"
	nt "$TOKEN_demo" 1 referrers --id "$SEC"
	[ "$OUT" = "$MISS" ] || fail "root/demo's token reads its own tenant's secret by identity: $OUT"
	nt "$TOKEN_demo" 1 referrers secret key --tenant demo
	[ "$OUT" = "$MISS" ] || fail "root/demo's token reads its own tenant's secret by name: $OUT"
	say "4. secret key in root/demo: the owner reads it; root/demo's own token gets the missing answer, by identity and by name"
	say "PASS 3"
fi

if wants 4; then
	step "4. A retiring referrer's kept reference, until its tombstone"
	# A stopped fake node reports nothing, so web's instance stays placed and web
	# stays retiring.
	kill -STOP "$FPID"
	nx 0 delete workload web --tenant demo
	need "  retire workload web $WEB rev " "delete workload web"
	[ "$(state "$WEB")" = retiring ] || fail "web is $(state "$WEB") after its delete"
	nx 0 referrers workload api --tenant demo
	say "$OUT"
	need "3 referrers" "referrers api, web retiring"
	need "  workload web $WEB in root/demo (retiring), through calls[0]: a kept reference; a delete waits for it" "referrers api, web retiring"
	nx 0 referrers workload api --tenant demo --json
	say "$OUT" | grep -q "\"id\": \"$WEB\"" || fail "the JSON lacks web: $OUT"
	[ "$(jeffects | sort | tr '\n' ' ')" = "refuses refuses waits " ] || fail "the JSON's effects are $(jeffects | tr '\n' ' '), want refuses refuses waits"
	say "1. delete web with its node stopped: web is retiring, and api's referrers list it as retiring, a kept reference a delete waits for"
	say "PASS 4.1"
	kill -CONT "$FPID"
	waitfor 30 retired get --id "$WEB" --field state
	nx 0 referrers workload api --tenant demo
	need "2 referrers" "referrers api, web retired"
	has "$WEB" && fail "web is still listed after its tombstone: $OUT"
	[ "$(rlines | wc -l | tr -d ' ')" = 2 ] || fail "referrers api lists other than 2 referrers: $OUT"
	say "2. the node continues: web is retired, and the list is route api and c1"
	say "PASS 4.2"
	nested_reads
	say "PASS 4"
fi

if wants 5; then
	step "5. The last referrer goes, and the delete completes"
	at "$X/drop-rest.json" demo
	[ "$(state "$RT")" = retired ] || fail "route api is $(state "$RT") after its delete"
	[ "$(state "$C1")" = retired ] || fail "c1 is $(state "$C1") after its delete"
	nx 0 referrers workload api --tenant demo
	need "no referrers" "referrers api, nothing left"
	[ "$(rlines | wc -l | tr -d ' ')" = 0 ] || fail "referrers api lists a referrer: $OUT"
	say "1. route api and c1 deleted in one changeset: api has no referrers"
	nx 0 delete workload api --tenant demo
	need "  retire workload api $API rev " "delete workload api"
	waitfor 30 retired get --id "$API" --field state
	nx 0 referrers --id "$API"
	need "workload api $API in root/demo (retired)" "referrers of the retired api"
	need "no referrers" "referrers of the retired api"
	has "decisions that" && fail "the retired api still lists a decision: $OUT"
	nx 1 referrers workload api --tenant demo
	say "2. delete workload api: accepted, and api retires; by identity it has no referrers and no decision, and by name it is not found"
	say "PASS 5"
fi

if wants 6; then
	step "6. Three thousand referrers, within the read budget"
	printf '{"changes": [{"op": "put", "kind": "workload", "name": "hub", "fields": {"image": "docker.io/library/busybox:1.37"}}]}\n' >"$WORK/hub.json"
	at "$WORK/hub.json" demo
	HUB=$(id workload hub demo)
	for part in 0 1 2; do
		f=$WORK/checks-$part.json
		{
			printf '{"changes": [\n'
			i=1
			while [ $i -le 1000 ]; do
				n=$((part * 1000 + i))
				sep=,
				[ $i = 1000 ] && sep=
				printf '  {"op": "put", "kind": "check", "name": "h%04d", "fields": {"target": "hub"}}%s\n' "$n" "$sep"
				i=$((i + 1))
			done
			printf ']}\n'
		} >"$f"
		at "$f" demo
	done
	TIMEFORMAT=%R
	T=$({ time NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" referrers workload hub --tenant demo --dir "$D" >"$WORK/page0" 2>&1; } 2>&1) || fail "referrers hub: $(cat "$WORK/page0")"
	OUT=$(cat "$WORK/page0")
	need "3000 referrers" "referrers hub"
	need "truncated: this page shows 500 of 3000 referrers; the next page: --after " "referrers hub"
	need "each page is its own read, at the index on its first line" "referrers hub"
	[ "$(rlines | wc -l | tr -d ' ')" = 500 ] || fail "the first page lists other than 500"
	say "1. referrers workload hub: 3000 referrers, the first 500 listed and the page says it truncated, in $T s"
	say "PASS 6.1"
	# Every page of 1,000, with --after, until one is not truncated.
	: >"$WORK/names"
	AFTER=""
	pages=0
	while :; do
		if [ -n "$AFTER" ]; then
			nx 0 referrers workload hub --tenant demo --limit 1000 --after "$AFTER"
		else
			nx 0 referrers workload hub --tenant demo --limit 1000
		fi
		pages=$((pages + 1))
		[ $pages -gt 5 ] && fail "more than 5 pages of 1000 for 3000 referrers"
		rlines | awk '{print $2}' >>"$WORK/names"
		AFTER=$(say "$OUT" | sed -n 's/^truncated: .* --after \(.*\)$/\1/p')
		[ -n "$AFTER" ] || break
	done
	[ "$(wc -l <"$WORK/names" | tr -d ' ')" = 3000 ] || fail "the pages list $(wc -l <"$WORK/names") referrers, want 3000"
	[ "$(sort -u "$WORK/names" | wc -l | tr -d ' ')" = 3000 ] || fail "the pages repeat a referrer"
	i=1
	while [ $i -le 3000 ]; do printf 'h%04d\n' $i; i=$((i + 1)); done >"$WORK/want"
	sort "$WORK/names" | cmp -s - "$WORK/want" || fail "the pages' names are not h0001 to h3000"
	say "2. $pages pages of at most 1000 with --after: h0001 to h3000, each once"
	nx 1 referrers workload hub --tenant demo --limit 1001
	need "a number from 1 to 1000" "referrers --limit 1001"
	say "3. --limit 1001 is refused: $OUT"
	nx 1 referrers workload hub --tenant demo --limit 0
	need "a number from 1 to 1000" "referrers --limit 0"
	say "4. --limit 0 is refused the same way: $OUT"
	say "PASS 6"
fi

nested_reads
if [ -n "$FPID" ]; then
	kill -CONT "$FPID" 2>/dev/null
	kill -TERM "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
fi
stop
rm -rf "$WORK"
say ""
say "PASS"
