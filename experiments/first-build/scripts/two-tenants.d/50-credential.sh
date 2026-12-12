#!/usr/bin/env bash
# Slice C1 of plans/two-tenants.md (the credential file; no --token) and slice 3 of
# plans/first-fifteen-minutes.md (the tool finds the cluster), which share their code
# (internal/cli/credential.go). It runs alone, on the laptop, with fake nodes and no machine,
# or sourced by scripts/two-tenants.sh after its setup. It needs bash 3.2, nc, and no jq or curl.
#
#   scripts/two-tenants.d/50-credential.sh                              # alone: builds, runs C1.7
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/50-credential.sh     # alone, a prebuilt binary
#   scripts/two-tenants.sh                                              # framed: its binary, no C1.7
#   CREDENTIAL_STAGE2=1 scripts/two-tenants.sh                          # framed, with C1.7
#   CREDENTIAL_STEPS="C1" scripts/two-tenants.d/50-credential.sh        # only these steps
#
# Steps: C1 (C1.1 to C1.6), 3 (3.1 to 3.6), C1.7 (scripts/stage2.sh, all its steps). C1.6 runs
# last, whatever is chosen. C1.7 runs alone unless CREDENTIAL_STAGE2=0, and under the frame only
# with CREDENTIAL_STAGE2=1, since it adds stage2.sh's whole run. Every line it prints starts
# with PASS, NOT RUN or FAIL. Under the frame it starts servers of its own, in a folder under
# the frame's WORK, and uses the frame's BIN; it builds nothing and changes no directory.
#
# The plan's table "What isolation must be shown" gives C1 no row, so it claims none:
# rows:
#
# What it relies on from nextgen:
#   - `token add ... --out FILE [--dir DIR]` writes a JSON credential file with "server" and
#     "token" lines, mode 0600, and prints no token; a second run refuses: "is there already".
#   - The lookup order: --token refused ("--token is refused"); NEXTGEN_CREDENTIAL; NEXTGEN_TOKEN;
#     $XDG_CONFIG_HOME/nextgen/credential; the install's /etc/nextgen/owner.token, with the
#     server from /var/lib/nextgen/server/nextgen.addr, both under NEXTGEN_TEST_ROOT when
#     NEXTGEN_TEST_HOOKS=1. A file readable by group or others: "has mode 0NNN" and "chmod 600".
#     A credential with another --server or --dir: "is for URL; this command names OTHER".
#     No credential at all: "Looked, in order, at:", one line per place, then "next:".
#   - `agent --token` is refused on every machine ("--token is refused"), before anything else.
#   - fake run takes NEXTGEN_TOKEN when --token is not given.
set -u

# Framed: scripts/two-tenants.sh sourced this file, and gave BIN, ROOT, WORK, D, the tokens
# and the helper pass.
FRAMED=0
if [ -n "${TOKEN_root:-}" ] && [ -n "${D:-}" ] && [ -n "${BIN:-}" ] && declare -F pass >/dev/null; then
	FRAMED=1
fi
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
if [ $FRAMED = 1 ]; then
	WORK=$(mktemp -d "$WORK/credential.XXXXXX")
	FRAME_TOKENS="$TOKEN_root ${TOKEN_a:-} ${TOKEN_b:-} ${TOKEN_a_root:-} ${TOKEN_b_root:-} ${TOKEN_a_reader:-} ${TOKEN_node:-}"
	STAGE2=${CREDENTIAL_STAGE2:-0}
else
	ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
	WORK=$(mktemp -d "$TMPROOT/credential.XXXXXX")
	BIN=${NEXTGEN:-$WORK/nextgen}
	FRAME_TOKENS=""
	STAGE2=${CREDENTIAL_STAGE2:-1}
fi
SCRIPTS=$ROOT/scripts
STEPS=${CREDENTIAL_STEPS:-"C1 3 C1.7"}
SCALE=10
STEP=""
PIDS=""
SAMPLER=""
NCPID=""

say() { printf '%s\n' "$*"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
# ok STEP TEXT: a PASS line, through the frame's pass when framed, so that the frame counts it.
ok() {
	if [ $FRAMED = 1 ]; then
		pass "$@"
	else
		local id=$1
		shift
		say "PASS $id $*"
	fi
}
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup() {
	for p in $SAMPLER $NCPID $PIDS; do kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
}
trap cleanup EXIT

# Nothing the person running this has set may answer for the script: no credential of theirs,
# no token in their shell, no install of theirs.
unset NEXTGEN_TOKEN NEXTGEN_CREDENTIAL NEXTGEN_AUTHORITY NEXTGEN_TEST_ROOT
export XDG_CONFIG_HOME=$WORK/cfg
mkdir -p "$XDG_CONFIG_HOME"
[ $FRAMED = 1 ] || export NEXTGEN_READ_CHECK=$WORK/nested-reads

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
sum() { cksum <"$1"; }
credtoken() { sed -n 's/^  "token": "\(.*\)",*$/\1/p' "$1"; }

# start DIR TOKENS: a server with the test hooks on; its pid is added to PIDS.
start() {
	local dir=$1 tok=$2 i=0 pid
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$dir" --tokens "$tok" --secret-key "$dir.secrets.key" --time-scale "$SCALE" >>"$dir.out" 2>>"$dir.err" &
	pid=$!
	PIDS="$PIDS $pid"
	while [ ! -s "$dir/nextgen.addr" ]; do
		kill -0 "$pid" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
}

# A listener that is not a nextgen server: whatever reaches it is kept in nc.out. It answers
# nothing, and stops after one connection, so "still listening and nothing kept" means nothing
# was sent to it.
listen() {
	local i
	for i in 1 2 3 4 5; do
		NCPORT=$((40000 + RANDOM % 20000))
		: >"$WORK/nc.out"
		nc -l 127.0.0.1 "$NCPORT" >"$WORK/nc.out" 2>&1 &
		NCPID=$!
		sleep 0.3
		kill -0 "$NCPID" 2>/dev/null && return 0
	done
	fail "nc could not listen on 127.0.0.1"
}
untouched() { kill -0 "$NCPID" 2>/dev/null && [ ! -s "$WORK/nc.out" ]; }

if ! command -v nc >/dev/null; then
	fail "nc is needed, to stand for another server and see what reaches it"
fi
if [ $FRAMED = 0 ]; then
	if [ -z "${NEXTGEN:-}" ]; then
		(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	fi
	say "running on $(uname -s) $(uname -m)"
fi

# The arguments of every process this script starts (its binary, or its work directory),
# sampled while it runs (C1.6, 3.2). Other runs on the machine are not this script's.
(while :; do ps -axww -o command= 2>/dev/null | grep -F -e "$BIN" -e "$WORK"; sleep 0.1; done) >"$WORK/ps.log" &
SAMPLER=$!

STEP=setup
DA=$WORK/a DB=$WORK/b TA=$WORK/a.tokens TB=$WORK/b.tokens
OWNER_A=$("$BIN" token add --file "$TA" --person owner --role admin | tail -1) || fail "token add on a"
OWNER_B=$("$BIN" token add --file "$TB" --person owner --role admin | tail -1) || fail "token add on b"
start "$DA" "$TA"
start "$DB" "$TB"
URL_A="http://$(cat "$DA/nextgen.addr")" URL_B="http://$(cat "$DB/nextgen.addr")"
printf '{"changes": [{"op": "put", "kind": "tenant", "name": "c12", "fields": {"description": "C1.2"}}]}\n' >"$WORK/c12.json"
printf '{"changes": [{"op": "put", "kind": "tenant", "name": "t31", "fields": {"description": "slice 3"}}]}\n' >"$WORK/t31.json"
printf '{"changes": [{"op": "put", "kind": "tenant", "name": "t36", "fields": {"description": "slice 3"}}]}\n' >"$WORK/t36.json"
printf 'export const t32 = tenant("t32", { description: "slice 3, from a source file" });\n' >"$WORK/t32.ts"
DECOY=c14-decoy-not-a-token-$RANDOM$RANDOM
TOKENS="$OWNER_A $OWNER_B"

if wants C1; then
	STEP=C1.1
	CA=$WORK/alice.credential
	n0=$(wc -l <"$TA")
	OUT=$("$BIN" token add --file "$TA" --person alice --role admin --out "$CA" --dir "$DA" 2>&1) || fail "token add --out: $OUT"
	[ -f "$CA" ] || fail "no credential file: $OUT"
	[ "$(mode "$CA")" = 600 ] || fail "the credential file has mode $(mode "$CA"), not 600"
	TOK_ALICE=$(credtoken "$CA")
	[ -n "$TOK_ALICE" ] || fail "the credential file holds no token: $(sed 's/"token": .*/"token": (hidden)/' "$CA")"
	TOKENS="$TOKENS $TOK_ALICE"
	case "$OUT" in *"$TOK_ALICE"*) fail "token add --out printed the token" ;; esac
	grep -q "^  \"server\": \"$URL_A\",\$" "$CA" || fail "the credential names another server than $URL_A"
	[ $(($(wc -l <"$TA") - n0)) = 1 ] || fail "token add --out did not add one line to the token file"
	s0=$(sum "$CA") n1=$(wc -l <"$TA")
	OUT=$("$BIN" token add --file "$TA" --person alice --role admin --out "$CA" --dir "$DA" 2>&1) && fail "a second token add --out over the same file succeeded: $OUT"
	say "$OUT" | grep -q "is there already" || fail "the second run's refusal does not say the file is there: $OUT"
	[ "$(sum "$CA")" = "$s0" ] || fail "the second run changed the credential file"
	[ "$(wc -l <"$TA")" = "$n1" ] || fail "the refused second run still added a token line"
	ok C1.1 "token add --out writes a file of mode 0600 and prints no token; a second run refuses to overwrite it"

	STEP=C1.2
	cred() { OUT=$(NEXTGEN_CREDENTIAL=$1 "$BIN" "${@:2}" 2>&1); }
	cred "$CA" apply -f "$WORK/c12.json" || fail "apply with the credential: $OUT"
	say "$OUT" | grep -q '^committed at index' || fail "apply did not commit: $OUT"
	cred "$CA" plan -f "$WORK/c12.json" || fail "plan with the credential: $OUT"
	say "$OUT" | grep -q '^plan for root, read at index' || fail "plan's first line does not name root: $OUT"
	say "$OUT" | grep -q '^= tenant c12 ' || fail "plan does not see the tenant apply made: $OUT"
	cred "$CA" get tenant c12 || fail "get with the credential: $OUT"
	say "$OUT" | grep -q '^tenant c12 in root$' || fail "get: $OUT"
	OUT=$(NEXTGEN_TOKEN=$OWNER_B "$BIN" get tenant c12 --tenant root --dir "$DB" 2>&1) && fail "tenant c12 is on server b too: the credential reached the wrong server"
	ok C1.2 "with NEXTGEN_CREDENTIAL set and no other flag, get, plan and apply reach the file's server"

	STEP=C1.3
	listen
	CG=$WORK/group.credential
	sed "s|^  \"server\": .*|  \"server\": \"http://127.0.0.1:$NCPORT\",|" "$CA" >"$CG"
	chmod 640 "$CG"
	cred "$CG" get tenant c12 && fail "a credential file of mode 0640 was used: $OUT"
	say "$OUT" | grep -q 'has mode 0640' || fail "the refusal does not name the mode: $OUT"
	say "$OUT" | grep -q "chmod 600 $CG" || fail "the refusal does not give the chmod: $OUT"
	untouched || fail "the server the file names received something: $(cat "$WORK/nc.out")"
	ok C1.3 "a credential file readable by group is refused before anything is sent"

	STEP=C1.4
	OUT=$("$BIN" get tenant c12 --tenant root --dir "$DA" --token "$DECOY" 2>&1) && fail "get --token was not refused: $OUT"
	say "$OUT" | grep -q -- '--token is refused' || fail "get --token: $OUT"
	O2=$(NEXTGEN_CREDENTIAL=$CA "$BIN" apply -f "$WORK/c12.json" --token="$DECOY" 2>&1) && fail "apply --token= was not refused: $O2"
	say "$O2" | grep -q -- '--token is refused' || fail "apply --token=: $O2"
	O3=$("$BIN" agent --server "https://127.0.0.1:1" --node c14 --token "$DECOY" --dir "$WORK/agent" 2>&1) && fail "agent --token was not refused: $O3"
	say "$O3" | grep -q -- '--token is refused' || fail "agent --token: $O3"
	say "$O3" | grep -q -- '--token-file' || fail "the agent's refusal does not name --token-file: $O3"
	case "$OUT$O2$O3" in *"$DECOY"*) fail "a refusal printed the token given" ;; esac
	[ ! -e "$WORK/agent" ] || fail "the refused agent made its state directory"
	ok C1.4 "--token on a CLI command and on agent is refused, and the token given is in no output"

	STEP=C1.5
	untouched || fail "the listener was reached before this step"
	cred "$CA" get tenant c12 --server "http://127.0.0.1:$NCPORT" && fail "a credential was sent to another --server: $OUT"
	say "$OUT" | grep -q "is for $URL_A; this command names http://127.0.0.1:$NCPORT" || fail "the refusal does not name both servers: $OUT"
	untouched || fail "the other server received a request: $(cat "$WORK/nc.out")"
	cred "$CA" get tenant c12 --dir "$DB" && fail "a credential was sent to another --dir: $OUT"
	say "$OUT" | grep -q "is for $URL_A; this command names --dir $DB" || fail "--dir of another server: $OUT"
	cred "$CA" get tenant c12 --dir "$DA" || fail "--dir of the credential's own server was refused: $OUT"
	ok C1.5 "a credential file with --server of another server is refused, naming both; the other server received no request"
	kill "$NCPID" 2>/dev/null
	wait "$NCPID" 2>/dev/null
	NCPID=""
fi

if wants 3; then
	STEP=3.1
	R=$WORK/root
	mkdir -p "$R/etc/nextgen" "$R/var/lib/nextgen"
	chmod 700 "$R/etc/nextgen"
	# As install.sh makes them: the token file, the owner's token alone in a root-only file.
	(umask 077 && "$BIN" token add --file "$R/etc/nextgen/tokens" --person owner --role admin | tail -1 >"$R/etc/nextgen/owner.token") || fail "token add for the install"
	OWNER_R=$(cat "$R/etc/nextgen/owner.token")
	TOKENS="$TOKENS $OWNER_R"
	DR=$R/var/lib/nextgen/server
	start "$DR" "$R/etc/nextgen/tokens"
	inst() { OUT=$(NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_ROOT=$R "$BIN" "$@" 2>&1); }
	inst apply -f "$WORK/t31.json" || fail "apply with no flag and no variable: $OUT"
	say "$OUT" | grep -q '^committed at index' || fail "apply: $OUT"
	inst list tenant || fail "list with no flag and no variable: $OUT"
	say "$OUT" | grep -q '^t31 ' || fail "list does not show t31: $OUT"
	OUT=$(NEXTGEN_TOKEN=$OWNER_R "$BIN" get tenant t31 --tenant root --dir "$DR" 2>&1) || fail "t31 is not on the install's server: $OUT"
	ok 3.1 "with a token file and an address file in a test root, list and apply run with no flag and no variable (the test root is NEXTGEN_TEST_ROOT, under NEXTGEN_TEST_HOOKS=1)"

	STEP=3.2
	# The arguments are checked at the end with the rest. The environment of the evaluator a
	# source file starts is read where the system lets a user read it (Linux's /proc).
	ENVSEEN=""
	if [ -r /proc/self/environ ]; then
		(while :; do
			for p in /proc/[0-9]*; do
				tr '\0' ' ' <"$p/cmdline" 2>/dev/null | grep -q 'evaluate --child' || continue
				tr '\0' '\n' <"$p/environ" 2>/dev/null | grep -F "$OWNER_R" >/dev/null && echo "pid ${p#/proc/}"
				echo seen >>"$WORK/env.children"
			done
			sleep 0.01
		done) >"$WORK/env.hits" &
		EP=$!
		PIDS="$PIDS $EP"
	fi
	inst apply -f "$WORK/t32.ts" || fail "apply of a source file: $OUT"
	say "$OUT" | grep -q '^committed at index' || fail "apply of a source file: $OUT"
	if [ -r /proc/self/environ ]; then
		kill "$EP" 2>/dev/null
		wait "$EP" 2>/dev/null
		[ ! -s "$WORK/env.hits" ] || fail "the evaluator's environment held the token: $(cat "$WORK/env.hits")"
		[ -s "$WORK/env.children" ] && ENVSEEN="; the evaluator's environment was read while it ran" || ENVSEEN="; the evaluator ended before its environment was read"
	else
		ENVSEEN="; no child's environment can be read on $(uname -s), so that half rests on the code (the token from a file is never put in the environment, and NEXTGEN_TOKEN is removed from it before a child starts)"
	fi
	ok 3.2 "the token is in no process's arguments and no child's environment during the command (the arguments: checked at C1.6$ENVSEEN)"

	STEP=3.3
	chmod 644 "$R/etc/nextgen/owner.token"
	inst list tenant && fail "a token file of mode 0644 was used: $OUT"
	say "$OUT" | grep -q 'has mode 0644' || fail "the refusal does not name the mode: $OUT"
	say "$OUT" | grep -q "chmod 600 $R/etc/nextgen/owner.token" || fail "the refusal does not give the chmod: $OUT"
	chmod 600 "$R/etc/nextgen/owner.token"
	ok 3.3 "a token file readable by others is refused, and the message names the mode"

	STEP=3.4
	mv "$R/etc/nextgen/owner.token" "$R/etc/nextgen/owner.token.away"
	inst list tenant && fail "list with no token anywhere succeeded: $OUT"
	for w in "Looked, in order, at:" "NEXTGEN_CREDENTIAL: not set" "NEXTGEN_TOKEN: not set" \
		"$XDG_CONFIG_HOME/nextgen/credential: not there" "$R/etc/nextgen/owner.token: not there" "next: install a cluster"; do
		say "$OUT" | grep -qF -- "$w" || fail "the message lacks \"$w\": $OUT"
	done
	say "     with nothing found, it prints:"
	say "$OUT" | sed "s|$WORK|WORK|g; s/^/       /"
	mv "$R/etc/nextgen/owner.token.away" "$R/etc/nextgen/owner.token"
	if [ "$(id -u)" != 0 ]; then
		chmod 000 "$R/etc/nextgen/owner.token"
		inst list tenant && fail "a token file this user cannot read was used: $OUT"
		say "$OUT" | grep -qF "$R/etc/nextgen/owner.token: there, readable by root only" || fail "an unreadable token file: $OUT"
		say "$OUT" | grep -qF "sudo nextgen list tenant" || fail "the message does not give the command with sudo: $OUT"
		chmod 600 "$R/etc/nextgen/owner.token"
		W34=", and with the install's file unreadable it gives the command again with sudo"
	else
		W34=" (as root, the unreadable case is not shown)"
	fi
	ok 3.4 "with no file found, the message names each path tried$W34"

	STEP=3.5
	OUT=$(NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_ROOT=$R NEXTGEN_TOKEN=$OWNER_A "$BIN" get tenant c12 --tenant root --dir "$DA" 2>&1) || fail "NEXTGEN_TOKEN with --dir: $OUT"
	OUT=$(NEXTGEN_TOKEN=$OWNER_A "$BIN" status --server "$URL_A" 2>&1) || fail "NEXTGEN_TOKEN with --server: $OUT"
	OUT=$(NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_ROOT=$R NEXTGEN_TOKEN=$OWNER_R "$BIN" get tenant t31 --tenant root 2>&1) || fail "NEXTGEN_TOKEN with no server, on the install's machine: $OUT"
	# A variable given wins over the install's file: the credential for b reaches b.
	CB=$WORK/bob.credential
	OUT=$("$BIN" token add --file "$TB" --person bob --role admin --out "$CB" --server "$URL_B" 2>&1) || fail "token add --out --server: $OUT"
	TOKENS="$TOKENS $(credtoken "$CB")"
	OUT=$(NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_ROOT=$R NEXTGEN_CREDENTIAL=$CB "$BIN" list tenant 2>&1) || fail "NEXTGEN_CREDENTIAL beside the install's file: $OUT"
	say "$OUT" | grep -q '^t31 ' && fail "NEXTGEN_CREDENTIAL lost to the install's file: $OUT"
	# The install's token is held to the install's server, as a credential is (decision 8).
	inst get tenant c12 --dir "$DA" && fail "the install's token was sent to another server: $OUT"
	say "$OUT" | grep -q "is for http://$(cat "$DR/nextgen.addr"); this command names --dir $DA" || fail "the install's token with another --dir: $OUT"
	ok 3.5 "NEXTGEN_TOKEN, --dir and --server work as before, and a variable given wins over a file; --token is refused, not warned (C1.4: two-tenants.md's decision 7 replaces decision 10's warning)"

	STEP=3.6
	inst plan -f "$WORK/t36.json" || fail "plan with no --tenant: $OUT"
	first=$(say "$OUT" | head -1)
	case "$first" in "plan for root, read at index "*) ;; *) fail "plan's first line does not name the token's tenant: $first" ;; esac
	inst apply -f "$WORK/t36.json" || fail "apply with no --tenant: $OUT"
	OUT=$(NEXTGEN_TOKEN=$OWNER_R "$BIN" get tenant t36 --tenant root --dir "$DR" 2>&1) || fail "t36 is not in root: $OUT"
	ok 3.6 "a write with no --tenant goes to the token's tenant, and the plan's first line names it"
fi

if wants C1.7 && [ "$STAGE2" = 1 ]; then
	STEP=C1.7
	# stage2.sh reads STEPS too: none must reach it, or it runs no step and passes.
	OUT=$(env -u STEPS NEXTGEN="$BIN" bash "$SCRIPTS/stage2.sh" 2>&1) || fail "stage2.sh: $(say "$OUT" | tail -15)"
	say "$OUT" | tail -1 | grep -qx PASS || fail "stage2.sh did not end in PASS: $(say "$OUT" | tail -5)"
	n=$(say "$OUT" | grep -cE '^== [0-9]+\.')
	[ "$n" -ge 18 ] || fail "stage2.sh ran $n steps, not its 18 (steps 2 and 3 run as one)"
	ok C1.7 "stage2.sh passes with its node tokens in the environment (all its steps, 1 to 19)"
	say "NOT RUN C1.7 node-link.sh: it runs on a Linux host given by STAGE4_SSH, and this slice runs on the laptop only; its 13 changed lines were not run"
elif wants C1.7; then
	say "NOT RUN C1.7 stage2.sh and node-link.sh: under scripts/two-tenants.sh stage2.sh runs only with CREDENTIAL_STAGE2=1 (it adds its whole run); node-link.sh needs a Linux host given by STAGE4_SSH"
fi

STEP=C1.6
kill "$SAMPLER" 2>/dev/null
wait "$SAMPLER" 2>/dev/null
SAMPLER=""
# What ran first: no process's arguments held a token or a --token flag. Framed, the frame's
# own server, fake node and tokens are in the sample too.
[ -s "$WORK/ps.log" ] || fail "no process list was sampled"
for t in $TOKENS $FRAME_TOKENS; do
	grep -qF -- "$t" "$WORK/ps.log" && fail "a process's arguments held a token: $(grep -F -- "$t" "$WORK/ps.log" | head -1 | cut -c1-80)..."
done
FLAGGED=$(grep -E -- '--token([= ]|$)' "$WORK/ps.log" | grep -v -- "$DECOY" | grep -v 'grep ' | head -3)
[ -z "$FLAGGED" ] || fail "a process ran with --token: $(say "$FLAGGED" | cut -c1-120)"
# Then the lines under scripts/ that hold --token. Three are let through, by name: the earlier
# release's fake node in carry-forward.sh (the same reason as logs.sh's), the earlier
# release's fake node in logs.sh, whose binary takes its token no other way, and this script's
# own refusals, which pass a decoy.
LEFT=$(grep -rnE -- '--token([^s-]|$)' "$SCRIPTS" | grep -v "^$SCRIPTS/two-tenants.d/50-credential.sh:" | grep -v '"\$LOGS_OLD_NEXTGEN" fake run ' | grep -v "^$SCRIPTS/carry-forward.sh:.*\"\\\$OLD\" fake run ")
[ -z "$LEFT" ] || fail "lines under scripts/ hold --token: $LEFT"
[ "$(grep -rnE -- '--token([^s-]|$)' "$SCRIPTS/logs.sh" | wc -l | tr -d ' ')" = 1 ] || fail "logs.sh holds more than the one earlier-release line"
ok C1.6 "no line under scripts/ holds --token, and during a run of this script no process's arguments held a token ($(sort -u "$WORK/ps.log" | wc -l | tr -d ' ') distinct command lines sampled; let through by name: logs.sh's earlier-release fake node under LOGS_OLD_NEXTGEN, and this script's decoy)"

[ -s "$NEXTGEN_READ_CHECK" ] && fail "a nested read of the store: $(sort -u "$NEXTGEN_READ_CHECK")"
cleanup
PIDS=""
rm -rf "$WORK"
[ $FRAMED = 1 ] || say "PASS credential: C1 and slice 3"
exit 0
