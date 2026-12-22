#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2029,SC2015 # commands quoted to run on the node; A && B || fail
# one-application.d/credential.sh, run by scripts/one-application.sh: group C of
# plans/one-application.md, a credential rotated by one command (decision 6). Each PASS line
# carries the slice's letter; C.1 to C.5 are the plan's words. Steps run on this computer with one
# server and one fake node (`nextgen fake run`, time scale 10) where they can. A step that needs a
# real Postgres says so, and is skipped by name when its machine is not set.
#
#   scripts/one-application.sh C                       # the steps on this computer
#   ONEAPP_C_SSH=HOST scripts/one-application.sh C     # also C.1, C.3 and C.5 on a real node
#
# On this computer:
#   C.1s  the database's start command, taken from examples/tasks as the server evaluates it, run
#         by sh with stand-ins for pg_ctl, psql and the image's entrypoint that record their
#         arguments, their environment, psql's input and the order of calls. On data that is
#         there: Postgres on a socket of its own, psql, Postgres stopped, then the entrypoint
#         with no password file named; psql reads the value from the secret's file itself; a
#         start whose password step fails, or whose secret file is empty, serves nothing. On the
#         first start: the entrypoint alone, given the file. The value, a marker made for the
#         run, is in no argument, no environment, no output and not in psql's input. The secret's
#         path is the one text changed in the command, to a file in the run's folder.
#   C.1f  one command, secret generate, on the fake node: one changeset, both workloads at the
#         new version, each restarted at a new generation, and the command's last lines name
#         both and the version each now runs.
#   C.2   the plan of that command names both and writes nothing: the secret's and both
#         workloads' revisions, and the secret's latest version, are what they were.
#   C.3f  no value of either version (revealed by the owner into a file of the run's, mode 0600)
#         is in the commands typed, their output, the server's folder and logs, the fake node's
#         folder and log, or the instances' output as the API serves it; raw or in base64.
#   C.4   the output says the old version is kept, with its value, and gives the command that
#         destroys it; secret show says its value is there; the command, run with --plan,
#         would destroy it.
#
# On a real node (ONEAPP_C_SSH, and ONEAPP_SSH_CONFIG if set, each from the environment or
# experiments/local.env, none printed): a machine installed from a bundle of this tree with
# install --data (W0.0 leaves N so), passwordless sudo, python3 and curl, not marked live. The
# script applies the application from this tree's examples/tasks to root/home (generating its two
# secrets when they are missing; refusing when the server runs another image than this tree
# declares, since the walk's task 6 upgrades it), waits for both workloads, and then:
#   C.5's copy  the database is held, the files of its volume's data folder (what the instance
#         sees) are copied as root from the node's mount to a root-only folder, and the hold is
#         lifted; this is the volume "as it was before the rotation"
#   C.1   secret generate tasks-db password; both workloads restart and are ready at the new
#         version, and the database's output says the password step set it; the application
#         registers an account, signs in, writes a project and reads it back through its API
#         from the node; a job of the tenant given the old version (in a secret of the
#         harness's own, scripts/oneapp/harness.py probe) is refused by Postgres
#   C.3   every version of every secret in root/home and root, revealed into a root-only folder
#         in memory (harness.py values), looked for raw and in base64 in: the command, its
#         output, both workloads' output of every generation since the application was ready
#         as the API serves it, the node's journal since the run began, the arguments and
#         environment of every process on the host (/proc), and every file under
#         /var/lib/nextgen (the volumes' files included), /etc/nextgen, /var/log, /root, /home,
#         /tmp and /var/tmp; locations only are printed. The agent's secret files, in its ramfs
#         under /run/nextgen/secrets, are inside the instances and are not looked in
#   C.5   the database held again, its data folder's files put back from the copy, the hold lifted:
#         the database starts on the old data ("Skipping initialization", never initdb), its
#         output says the password step set the present version, and the application
#         registers, signs in, writes and reads
# Its folder there, /var/tmp/oneapp-c, is removed after a pass and kept after a failure. The
# application stays applied. The script never creates, starts, stops or deletes a machine.
#
# ONEAPP_BREAK=pwstep takes the password step out of the database's start command, in the run's
# copy of examples/tasks (the "${passwordStep}" in app.ts). C.1s fails: on data that is there the
# server starts with no password step before it. The fake node does not run the command, so C.1f
# to C.4 pass. On a real node C.1 fails with the application refused by its database. Since the
# script stops at its first failure, the break on a node is run with ONEAPP_C_STEPS=node, which
# skips the steps on this computer and runs the node's alone; the node then runs the broken copy.
# After it, the node's /var/tmp/oneapp-c is kept, and applying this tree's examples/tasks again
# puts the password step back.
#
# What it relies on from nextgen: `evaluate -f FILE.ts --tenant T --json`; the secret commands'
# last lines "restarted: workload W, which now runs version N of secret S", "would restart: ...",
# "kept: version N of secret S, with its value; nothing runs it now. nextgen secret destroy S
# --version N --tenant T destroys its value" and "nothing was written"; `get KIND NAME --field
# rev|id|secret_versions`; `view workload W --field instance.generation|instance.state|ready|
# address`; `secret reveal`, `secret show`, `logs workload W --generation G`. On the node: a
# volume's filesystem is mounted at /var/lib/nextgen/agent/volumes/ID and the instance sees its
# data folder (internal/agent/volume, DataDir), and the mount stays while the instance is held.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
case ${1:-C} in C) ;; *) echo "usage: scripts/one-application.sh [C]" >&2; exit 2 ;; esac
say() { printf '%s\n' "$*"; }
STEP=setup PASSED=0 OUT="" CODE=0 PID="" NPID=""
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -n "${WORK:-}" ] && say "work folder kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
machine() {
	eval "[ -n \"\${$1:-}\" ]" && return 0
	[ -f "$ROOT/../local.env" ] || return 0
	eval "$1=\$(sed -n 's/^\\(export \\)\\{0,1\\}$1=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
}

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/one-application-c.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
NODE=fake-a SCALE=10 T=root/home
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
cleanup() {
	local p
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
vf() { nx 0 view workload "$1" --tenant "$T" --field "$2"; say "$OUT"; }
gf() { nx 0 get "$1" "$2" --tenant "$T" --field "$3"; say "$OUT"; }
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\""
		sleep 0.2
	done
}

# c_scan VALUESDIR PLACE...: every file under each PLACE (a file or a folder) that holds one of the
# values, raw or in base64 at each of the three alignments, as the node protocol carries a value.
# It prints where, never what, and the count last.
c_scan() {
	python3 -I - "$@" <<'PY'
import base64, os, sys
vals = []
for fn in sorted(os.listdir(sys.argv[1])):
    v = open(os.path.join(sys.argv[1], fn), "rb").read()
    pats = [v] + [base64.b64encode(v[o:o + (len(v) - o) // 3 * 3]) for o in range(3)]
    vals.append((fn, [p for p in pats if len(p) >= 8]))
found = 0
places = sys.argv[2:]
for place in places:
    walk = [(os.path.dirname(place), [], [os.path.basename(place)])] if os.path.isfile(place) else os.walk(place)
    for root, _, files in walk:
        for name in files:
            p = os.path.join(root, name)
            try:
                if os.path.islink(p) or not os.path.isfile(p):
                    continue
                data = open(p, "rb").read()
            except OSError:
                continue
            for label, pats in vals:
                if any(x in data for x in pats):
                    found += 1
                    print("found %s in %s" % (label, os.path.relpath(p, os.path.dirname(place.rstrip("/")))))
print("scan: %d values looked for in %d places; %d found" % (len(vals), len(places), found))
PY
}

# ==== slice C: a credential rotated by one command ==== begin ====

# c_decl: the run's copy of examples/tasks, broken under ONEAPP_BREAK=pwstep, evaluated by the
# server into $WORK/tasks.json; the database's start command into $WORK/pg.sh.
c_decl() {
	mkdir -p "$WORK/tasks"
	cp "$ROOT/examples/tasks/app.ts" "$ROOT/examples/tasks/images.json" "$ROOT/examples/tasks/tasks.ts" "$WORK/tasks/" || fail "copying examples/tasks"
	if [ "${ONEAPP_BREAK:-}" = pwstep ]; then
		sed 's/`\${passwordStep}docker-entrypoint.sh/`docker-entrypoint.sh/' "$ROOT/examples/tasks/app.ts" >"$WORK/tasks/app.ts"
		cmp -s "$ROOT/examples/tasks/app.ts" "$WORK/tasks/app.ts" && fail "ONEAPP_BREAK=pwstep: no \${passwordStep} before the entrypoint in examples/tasks/app.ts"
		say "BREAK: the password step is out of the database's start command, in the run's copy of examples/tasks"
	fi
	nx 0 evaluate -f "$WORK/tasks/tasks.ts" --tenant "$T" --json
	say "$OUT" >"$WORK/tasks.json"
	python3 -I - "$WORK/tasks.json" "$WORK/pg.sh" "$WORK/pg.env" <<'PY' || fail "the database's workload in the evaluated declaration"
import json, sys
d = json.load(open(sys.argv[1]))
w = [c["fields"] for c in d["changes"] if c.get("kind") == "workload" and c.get("name") == "tasks-db"][0]
assert w["command"][:2] == ["sh", "-c"], w["command"][:2]
open(sys.argv[2], "w").write(w["command"][2])
open(sys.argv[3], "w").write("".join("%s=%s\n" % kv for kv in sorted(w["env"].items())))
PY
}

# c_stub: C.1s, the start command under stand-ins for Postgres's tools.
c_stub() {
	step "C.1s the database's start command, with stand-ins for Postgres's tools"
	local S=$WORK/stub sec rc first
	mkdir -p "$S/bin" "$S/run/secrets" "$S/data"
	sec=$S/run/secrets/db-password
	# The marker: 32 characters as secret generate makes them, written once, never printed.
	(umask 077 && python3 -I -c 'import secrets, string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(32)), end="")' >"$sec")
	# Each stand-in appends its name and arguments to calls, and its environment to env.NAME.N.
	cat >"$S/bin/stub" <<'EOF'
#!/bin/sh
n=$(basename "$0")
i=$(wc -l <"$STUB/calls" | tr -d ' ')
printf '%s' "$n" >>"$STUB/calls"
for a in "$@"; do printf ' [%s]' "$a" >>"$STUB/calls"; done
printf '\n' >>"$STUB/calls"
env >"$STUB/env.$n.$i"
case $n in
pg_ctl) exit "${STUB_PG_CTL_RC:-0}" ;;
psql)
	# psql reads its script on standard input; the stand-in keeps it, and does what psql does
	# with a backquoted \set: runs the command and keeps its output, of which it records only
	# the SHA-256.
	cat >"$STUB/psql.in.$i"
	c=$(sed -n 's/^\\set pw `\(.*\)`$/\1/p' "$STUB/psql.in.$i")
	[ -n "$c" ] && sh -c "$c" | shasum -a 256 | cut -d' ' -f1 >"$STUB/psql.read.$i"
	echo "stand-in psql: read its input"
	exit "${STUB_PSQL_RC:-0}" ;;
docker-entrypoint.sh)
	echo "stand-in entrypoint: the server would start here"
	exit 0 ;;
esac
EOF
	chmod 755 "$S/bin/stub"
	for n in pg_ctl psql docker-entrypoint.sh; do ln -sf stub "$S/bin/$n"; done
	sed "s|/run/secrets/db-password|$sec|g" "$WORK/pg.sh" >"$S/pg.sh"
	# run CASE: the command once, with the declaration's environment, the secret's path in it
	# changed as in the command, and PGDATA in the run's folder; its output in $S/out.CASE.
	run() {
		: >"$S/calls"
		rm -f "$S"/env.* "$S"/psql.*
		# shellcheck disable=SC2046,SC2086 # the declaration's environment, one NAME=VALUE a word; STUB_ENV likewise
		env -i PATH="$S/bin:/usr/bin:/bin" HOME="$S" STUB="$S" PGDATA="$S/data" ${STUB_ENV:-} \
			$(sed "s|/run/secrets/db-password|$sec|g" "$WORK/pg.env") sh -c "$(cat "$S/pg.sh")" >"$S/out.$1" 2>&1
		rc=$?
		cp "$S/calls" "$S/calls.$1"
	}
	ev() { awk '{ print $1 }' "$S/calls" | tr '\n' ' '; }

	# On data that is there.
	printf '17\n' >"$S/data/PG_VERSION"
	run there
	[ "$rc" = 0 ] || fail "on data that is there the command exited $rc: $(cat "$S/out.there")"
	[ "$(ev)" = "pg_ctl psql pg_ctl docker-entrypoint.sh " ] ||
		fail "on data that is there, the calls were [$(ev)], want [pg_ctl psql pg_ctl docker-entrypoint.sh ]: the server must start only after the password step: $(cat "$S/out.there")"
	first=$(sed -n 1p "$S/calls")
	for want in "[start]" "[-D] [$S/data]" "listen_addresses=''" "unix_socket_directories=" "log_statement=none" "log_min_error_statement=panic" "log_min_duration_statement=-1"; do
		case $first in *"$want"*) ;; *) fail "the first pg_ctl lacks $want: $first" ;; esac
	done
	case $(sed -n 3p "$S/calls") in *"[stop]"*"[-m] [fast]"* | *"[-m] [fast]"*"[stop]"*) ;; *) fail "the second pg_ctl is not a fast stop: $(sed -n 3p "$S/calls")" ;; esac
	case $(sed -n 2p "$S/calls") in *"[-h] [$S/"*|*"[-h] [/"*) ;; *) fail "psql is not given the socket's folder: $(sed -n 2p "$S/calls")" ;; esac
	grep -q '^\\set pw `cat '"$sec"'`$' "$S/psql.in.1" || fail "psql's input does not read the password from the secret's file: $(cat "$S/psql.in.1")"
	grep -q "^ALTER ROLE :\"role\" PASSWORD :'pw';\$" "$S/psql.in.1" || fail "psql's input does not set the role's password from what it read"
	grep -q '^SET log_min_error_statement' "$S/psql.in.1" && grep -q '^\\set VERBOSITY terse$' "$S/psql.in.1" || fail "psql's session does not keep the statement out of the log and out of its own errors"
	[ "$(cat "$S/psql.read.1" 2>/dev/null)" = "$(shasum -a 256 <"$sec" | cut -d' ' -f1)" ] || fail "what psql read is not the secret file's content"
	grep -q '^POSTGRES_PASSWORD_FILE=' "$S/env.docker-entrypoint.sh.3" && fail "on data that is there the entrypoint is still given POSTGRES_PASSWORD_FILE"
	grep -q '^password step: the role.s password is the secret.s present version' "$S/out.there" || fail "the command does not say the password was set: $(cat "$S/out.there")"
	grep -q initdb "$S/out.there" && fail "on data that is there the output says initdb, which R.2 and I.5 read as a database made again"
	say "on data that is there: $(sed 's/ \[[^]]*\]//g' "$S/calls" | tr '\n' ' ')in that order; the first Postgres listens on a socket only and logs no statement; psql reads the file itself; the entrypoint is given no password file"

	# The first start.
	rm -f "$S/data/PG_VERSION"
	run first
	[ "$rc" = 0 ] && [ "$(ev)" = "docker-entrypoint.sh " ] || fail "on the first start the calls were [$(ev)], exit $rc, want the entrypoint alone"
	grep -q "^POSTGRES_PASSWORD_FILE=$sec\$" "$S/env.docker-entrypoint.sh.0" || fail "on the first start the entrypoint is not given the secret's file"
	say "on the first start: the entrypoint alone, given POSTGRES_PASSWORD_FILE, which makes the data with it"

	# A password step that fails, and an empty secret file: nothing serves.
	printf '17\n' >"$S/data/PG_VERSION"
	STUB_ENV="STUB_PSQL_RC=3" run psqlfails
	[ "$rc" = 1 ] && [ "$(ev)" = "pg_ctl psql pg_ctl " ] || fail "when psql fails: exit $rc, calls [$(ev)], want exit 1 and no entrypoint"
	grep -q 'not serving' "$S/out.psqlfails" || fail "when psql fails the output does not say it serves nothing"
	mv "$sec" "$sec.keep" && : >"$sec"
	run empty
	[ "$rc" = 1 ] && [ "$(ev)" = "" ] || fail "with an empty secret file: exit $rc, calls [$(ev)], want exit 1 and no call"
	rm -f "$sec" && mv "$sec.keep" "$sec"
	say "a failed psql: exit 1, Postgres stopped, no entrypoint; an empty secret file: exit 1, no call"

	# The value: in no argument, environment, output or psql input of any case.
	mkdir -p "$S/v" && cp "$sec" "$S/v/marker"
	OUT=$(c_scan "$S/v" "$S"/calls.* "$S"/env.* "$S"/out.* "$S"/psql.in.* "$S/pg.sh")
	say "$OUT" | sed 's/^/  /'
	need "; 0 found" "the scan of the stand-ins' records"
	# The scan finds what is there: the secret's own file, looked at the same way.
	OUT=$(c_scan "$S/v" "$sec")
	need "; 1 found" "the scan of the secret's own file (the scan's control)"
	say "PASS C.1s the database's start command, run with stand-ins for Postgres's tools: on data that is already there it sets the role's password from the secret's file, over a socket of its own with no TCP listener, before the server starts; on the first start the image's entrypoint makes the data from the same file; a start that cannot set it serves nothing"
}

# c_fake: C.2, C.1f, C.4 and C.3f on the fake node.
c_fake() {
	local g1 g2 rs rw1 rw2 cmd n
	nx 0 apply -f "$WORK/tasks.json" --tenant "$T" --no-wait
	waitv 60 tasks-db ready ready
	waitv 60 tasks ready ready
	g1=$(vf tasks-db instance.generation) g2=$(vf tasks instance.generation)
	rs=$(gf secret tasks-db rev) rw1=$(gf workload tasks-db rev) rw2=$(gf workload tasks rev)
	: >"$WORK/typed.txt"

	step "C.2 the plan of the rotation"
	printf '%s\n' "nextgen secret generate tasks-db password --tenant $T --plan" >>"$WORK/typed.txt"
	nx 0 secret generate tasks-db password --tenant "$T" --plan
	say "$OUT" >"$WORK/out.plan"
	say "$OUT" | sed -n '/^secret /,$p' | sed 's/^/  | /'
	need "would restart: workload tasks, which would run version 2 of secret tasks-db"
	need "would restart: workload tasks-db, which would run version 2 of secret tasks-db"
	need "nothing was written"
	[ "$(gf secret tasks-db rev)" = "$rs" ] && [ "$(gf workload tasks-db rev)" = "$rw1" ] && [ "$(gf workload tasks rev)" = "$rw2" ] ||
		fail "the plan changed an object: secret $(gf secret tasks-db rev) (was $rs), tasks-db $(gf workload tasks-db rev) (was $rw1), tasks $(gf workload tasks rev) (was $rw2)"
	nx 0 secret show tasks-db --tenant "$T"
	need "latest: v1" "secret show after the plan"
	[ "$(vf tasks-db instance.generation)" = "$g1" ] && [ "$(vf tasks instance.generation)" = "$g2" ] || fail "the plan restarted a workload"
	say "the secret's and both workloads' revisions are as they were ($rs, $rw1, $rw2), the latest version is 1, no generation moved"
	say "PASS C.2 the plan of that command, shown first with --plan, names the workloads that restart and writes nothing"

	step "C.1f the rotation, one command, on the fake node"
	printf '%s\n' "nextgen secret generate tasks-db password --tenant $T" >>"$WORK/typed.txt"
	nx 0 secret generate tasks-db password --tenant "$T"
	say "$OUT" >"$WORK/out.generate"
	say "$OUT" | sed 's/^/  | /'
	need "secret root/home/tasks-db: version 2"
	n=$(say "$OUT" | grep -c '^changeset ')
	[ "$n" = 1 ] || fail "the command wrote $n changesets, want 1"
	need "  update workload tasks "
	need "  update workload tasks-db "
	[ "$(say "$OUT" | tail -3 | head -2)" = "restarted: workload tasks, which now runs version 2 of secret tasks-db
restarted: workload tasks-db, which now runs version 2 of secret tasks-db" ] || fail "the command's last lines do not name both workloads and their version: $(say "$OUT" | tail -3)"
	[ "$(gf workload tasks-db secret_versions | tr -d ' \n')" = '{"tasks-db":2}' ] || fail "tasks-db records $(gf workload tasks-db secret_versions)"
	[ "$(gf workload tasks secret_versions | tr -d ' \n')" = '{"tasks":1,"tasks-db":2}' ] || fail "tasks records $(gf workload tasks secret_versions)"
	waitv 60 tasks-db instance.generation $((g1 + 1))
	waitv 60 tasks instance.generation $((g2 + 1))
	waitv 60 tasks-db ready ready
	waitv 60 tasks ready ready
	say "one changeset; tasks-db at generation $((g1 + 1)) and tasks at $((g2 + 1)), each ready and recording version 2"
	say "PASS C.1f one command, secret generate, on the fake node: one changeset moves both workloads to the new version, each is restarted at a new generation, and the command ends by naming both and the version each now runs"

	step "C.4 the old version is kept"
	OUT=$(cat "$WORK/out.generate")
	need "kept: version 1 of secret tasks-db, with its value; nothing runs it now. nextgen secret destroy tasks-db --version 1 --tenant $T destroys its value"
	cmd=$(sed -n 's/^kept: .*\. \(nextgen secret destroy .*\) destroys its value$/\1/p' "$WORK/out.generate")
	nx 0 secret show tasks-db --tenant "$T"
	say "$OUT" | grep '^  v' | sed 's/^/  | /'
	say "$OUT" | grep '^  v1 ' | grep -q 'value destroyed' && fail "version 1's value is destroyed: $OUT"
	say "$OUT" | grep -q '^  v1 ' || fail "secret show lists no version 1: $OUT"
	# shellcheck disable=SC2086 # the printed command's words
	nx 0 ${cmd#nextgen } --plan
	need "secret root/home/tasks-db: the value of version 1 would be destroyed" "the printed command, run with --plan"
	say "the printed command, run with --plan: $(say "$OUT" | grep 'would be destroyed')"
	say "PASS C.4 the old version is kept, and the output gives the command that destroys it"

	step "C.3f no value of either version where it must not be, on this computer"
	mkdir -p "$WORK/v" && chmod 700 "$WORK/v"
	for n in 1 2; do
		(umask 077 && NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal tasks-db password --tenant "$T" --version $n --dir "$D" >"$WORK/v/tasks-db.v$n" 2>/dev/null) ||
			fail "the owner's reveal of version $n"
	done
	for w in tasks-db tasks; do
		nx any logs workload $w --tenant "$T"
		say "$OUT" >"$WORK/logs.$w"
	done
	OUT=$(c_scan "$WORK/v" "$WORK/typed.txt" "$WORK/out.plan" "$WORK/out.generate" "$WORK/logs.tasks-db" "$WORK/logs.tasks" "$D" "$D.out" "$D.err" "$A" "$A.out")
	say "$OUT" | sed 's/^/  /'
	need "; 0 found" "the scan"
	# The scan finds what is there: the revealed values themselves, looked at the same way.
	OUT=$(c_scan "$WORK/v" "$WORK/v")
	need "; 2 found" "the scan of the revealed values (the scan's control)"
	say "PASS C.3f no value of either version is in the commands typed, their output, the instances' output as the API serves it, the server's folder and logs, or the fake node's folder and log; the start command's part is C.1s"
}

# ---- C.1, C.3 and C.5 on a real node --------------------------------------------------------
c_machine() {
	machine ONEAPP_C_SSH
	machine ONEAPP_SSH_CONFIG
	if [ -z "${ONEAPP_C_SSH:-}" ]; then
		say ""
		say "SKIP C.1 one command, secret generate, on a running application with real Postgres: ONEAPP_C_SSH is not set: no node with the application"
		say "SKIP C.3 no value of either version in the command, its output, either instance's output or a file outside an instance, on a real node: ONEAPP_C_SSH is not set"
		say "SKIP C.5 the database's volume put back as it was before the rotation, on a real node: ONEAPP_C_SSH is not set"
		return 0
	fi
	local SSHO RD=/var/tmp/oneapp-c t0 g1 g2 ga1 ga2 v0 v1 o old
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${ONEAPP_SSH_CONFIG:-}" ] && SSHO=(-F "$ONEAPP_SSH_CONFIG" "${SSHO[@]}")
	onC() { ssh "${SSHO[@]}" "$ONEAPP_C_SSH" "$@"; }
	# cn SUB ARGS...: the node's half, as root; output in OUT.
	cn() {
		local q="" a
		for a in "$@"; do q="$q $(printf '%q' "$a")"; done
		OUT=$(onC "sudo -n bash $RD/node.sh$q" 2>&1 </dev/null)
		CODE=$?
	}

	step "C on the node: the application"
	onC "sudo -n true" || fail "the node does not answer ssh, or sudo asks for a password"
	onC "[ ! -e $RD ]" || fail "$RD exists on the node: another run is in progress, or a failed one left it"
	onC "sudo -n install -d -m 700 $RD $RD/tasks $RD/scan" || fail "making $RD on the node"
	c_node_script | onC "sudo -n tee $RD/node.sh >/dev/null" || fail "copying the node's half"
	onC "sudo -n tee $RD/harness.py >/dev/null" <"$ROOT/scripts/oneapp/harness.py" || fail "copying harness.py"
	for f in app.ts images.json tasks.ts; do onC "sudo -n tee $RD/tasks/$f >/dev/null" <"$WORK/tasks/$f" || fail "copying $f"; done
	cn check
	[ "$CODE" = 0 ] || fail "$OUT"
	t0=$(onC 'date +%s')
	cn app "$(python3 -I -c 'import json,sys; print([c["fields"]["image"] for c in json.load(open(sys.argv[1]))["changes"] if c.get("kind") == "workload" and c.get("name") == "tasks"][0])' "$WORK/tasks.json")" "${ONEAPP_BREAK:-}"
	[ "$CODE" = 0 ] || fail "the application did not come up: $OUT"
	say "$OUT" | sed 's/^/  /'
	cn view tasks-db instance.generation
	ga1=$OUT
	cn view tasks instance.generation
	ga2=$OUT

	step "C.5's copy: the database's volume before the rotation"
	cn copy-out
	[ "$CODE" = 0 ] || fail "$OUT"
	say "$OUT" | sed 's/^/  /'

	step "C.1 the rotation on a real node"
	cn nx get workload tasks-db --tenant $T --field secret_versions
	v0=$(say "$OUT" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["tasks-db"])') || fail "tasks-db's version: $OUT"
	cn view tasks-db instance.generation
	g1=$OUT
	cn view tasks instance.generation
	g2=$OUT
	cn rw credbefore
	[ "$CODE" = 0 ] || fail "the application does not read and write before the rotation: $OUT"
	say "  before: $OUT; tasks-db at version $v0, generations $g1 and $g2"
	printf '%s\n' "nextgen secret generate tasks-db password --tenant $T" >"$WORK/c-typed.txt"
	cn nx secret generate tasks-db password --tenant $T
	o=$OUT
	say "$o" >"$WORK/c-out.generate"
	say "$o" | sed 's/^/  | /'
	[ "$CODE" = 0 ] || fail "secret generate exited $CODE"
	v1=$(say "$o" | sed -n 's|^secret root/home/tasks-db: version \([0-9][0-9]*\)$|\1|p')
	[ -n "$v1" ] || fail "the command does not say which version it made"
	case $o in *"restarted: workload tasks, which now runs version $v1 of secret tasks-db"*"restarted: workload tasks-db, which now runs version $v1 of secret tasks-db"*) ;;
	*) fail "the command does not end by naming both workloads at version $v1" ;; esac
	cn wait-ready tasks-db "$g1" 300
	[ "$CODE" = 0 ] || fail "$OUT"
	cn wait-ready tasks "$g2" 300
	[ "$CODE" = 0 ] || fail "$OUT"
	cn nx logs workload tasks-db --tenant $T
	case $OUT in *"password step: the role's password is the secret's present version"*) ;; *) fail "the database's output does not say the password step set version $v1: $(say "$OUT" | tail -5)" ;; esac
	cn rw credafter
	[ "$CODE" = 0 ] || fail "the application does not read and write after the rotation: $OUT"
	say "  after: $OUT"
	cn probe-old "$v0"
	say "  $OUT"
	[ "$OUT" = "probe: the old password was refused" ] || fail "Postgres did not refuse the old password: $OUT"
	say "PASS C.1 one command, secret generate, on a running application with real Postgres: both workloads restart, the application reads and writes after it, and Postgres refuses the old password"

	step "C.3 no value of either version where it must not be, on a real node"
	onC "sudo -n tee $RD/scan/typed.txt >/dev/null" <"$WORK/c-typed.txt" && onC "sudo -n tee $RD/scan/output.txt >/dev/null" <"$WORK/c-out.generate" || fail "copying the command and its output to the node"
	cn scan "$t0" "$ga1" "$ga2"
	say "$OUT" | sed 's/^/  /'
	case $OUT in *"; 0 found"*) ;; *) fail "a value was found" ;; esac
	say "PASS C.3 no value of either version is in the command, its output, either instance's output as the API serves it, or a file outside an instance"

	step "C.5 the database on its volume as it was before the rotation"
	cn view tasks-db instance.generation
	g1=$OUT
	cn copy-back
	[ "$CODE" = 0 ] || fail "$OUT"
	say "$OUT" | sed 's/^/  /'
	cn wait-ready tasks-db "$g1" 300
	[ "$CODE" = 0 ] || fail "$OUT"
	cn nx logs workload tasks-db --tenant $T
	old=$OUT
	case $old in *"Skipping initialization"*) ;; *) fail "Postgres did not start on the data put back: $(say "$old" | tail -5)" ;; esac
	case $old in *initdb*) fail "Postgres made its data again: $(say "$old" | grep -m2 initdb)" ;; esac
	case $old in *"password step: the role's password is the secret's present version"*) ;; *) fail "the database's output does not say the password step set the present version: $(say "$old" | tail -5)" ;; esac
	cn rw credrestored 120
	[ "$CODE" = 0 ] || fail "the application does not read and write on the data put back: $OUT"
	say "  $OUT"
	say "PASS C.5 the database's volume put back as it was before the rotation, the database starts, takes the present password, and the application reads and writes"
	onC "sudo -n rm -rf $RD" && say "removed $RD on the node"
}

# c_node_script: the node's half, on standard output. It runs as root on the node, from $RD.
c_node_script() {
	cat <<'NODE'
#!/usr/bin/env bash
# The node's half of group C (scripts/one-application.d/credential.sh). Run as root from its folder.
set -u
RD=/var/tmp/oneapp-c T=root/home
export NEXTGEN_TOKEN NX=nextgen NX_AT="--dir /var/lib/nextgen/server"
NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token 2>/dev/null)
nx() { nextgen "$@" --dir /var/lib/nextgen/server; }
view() { nx view workload "$1" --tenant $T --field "$2" 2>/dev/null; }
die() { echo "$*"; exit 1; }
# wait_ready W GEN SECS: until W's generation is above GEN and it is ready.
wait_ready() {
	local i
	for i in $(seq "$3"); do
		[ "$(view "$1" instance.generation)" -gt "$2" ] 2>/dev/null && [ "$(view "$1" ready)" = ready ] && return 0
		sleep 1
	done
	die "$1: generation $(view "$1" instance.generation), ready $(view "$1" ready), after $3 s (was generation $2); its last output: $(nx logs workload "$1" --tenant $T --tail 5 2>&1 | tr '\n' ' ')"
}
hold() {
	python3 -I $RD/harness.py reput workload "$1" $T "hold=\"$2\"" >"$RD/hold-$1.json" && nx apply -f "$RD/hold-$1.json" --tenant $T --no-wait >/dev/null ||
		die "the hold $2 on $1 was not applied"
}
wait_held() {
	local i
	for i in $(seq 120); do [ "$(view "$1" instance.state)" = held ] && return 0; sleep 1; done
	die "$1 is not held after 120 s: $(view "$1" instance.state)"
}
mnt() {
	local id
	id=$(nx get volume tasks-db --tenant $T --field id) || die "no volume tasks-db"
	m=/var/lib/nextgen/agent/volumes/$id
	mountpoint -q "$m" || die "volume tasks-db ($id) is not mounted at $m"
	[ -s "$m/data/PG_VERSION" ] || die "no database in $m/data, the folder the instance sees"
	printf '%s' "$m/data"
}
case $1 in
check)
	[ -e /etc/nextgen/live ] && die "/etc/nextgen/live marks this machine live"
	[ -n "$NEXTGEN_TOKEN" ] && command -v nextgen >/dev/null || die "no nextgen install here (/etc/nextgen/owner.token, nextgen on PATH)"
	vgs nextgen >/dev/null 2>&1 || die "no volume group nextgen: install --data was not run"
	for p in python3 curl tar mountpoint; do command -v $p >/dev/null || die "needs $p"; done
	;;
app)
	# app IMAGE [BREAK]: kept before the loop, whose set -- replaces the arguments.
	img=$2 brk=${3:-}
	for s in "tasks-db password" "tasks secret"; do
		set -- $s
		nx secret show "$1" --tenant $T >/dev/null 2>&1 || nx secret generate "$1" "$2" --tenant $T >/dev/null || die "secret generate $1"
	done
	# app IMAGE: IMAGE is the server's image as this tree declares it. An application that runs
	# another (the walk's task 6 upgrades it) is not taken back to an older one.
	have=$(nx get workload tasks --tenant $T --field image 2>/dev/null)
	[ -z "$have" ] || [ "$have" = "$img" ] || die "workload tasks runs $have and this tree declares $img: not changed; a node whose application is this tree's, or has none"
	g1=$(view tasks-db instance.generation) g2=$(view tasks instance.generation)
	cd $RD/tasks && nx apply -f tasks.ts --tenant $T --no-wait >$RD/apply.out 2>&1 || die "apply: $(tail -3 $RD/apply.out)"
	# A workload the apply made or changed is waited for at a new generation (W0.0 leaves an
	# environment value, and the password step is new), else until it is ready.
	for w in tasks-db tasks; do
		[ $w = tasks-db ] && was=$g1 || was=$g2
		grep -Eq "^  (create|update) workload $w " $RD/apply.out && [ -n "$was" ] || was=-1
		wait_ready $w "$was" 300
	done
	if [ "$brk" = pwstep ]; then
		nx get workload tasks-db --tenant $T --field command | grep -q 'password step' && die "ONEAPP_BREAK=pwstep: tasks-db still runs the password step"
	else
		nx get workload tasks-db --tenant $T --field command | grep -q 'password step' || die "tasks-db runs a command with no password step: not this tree's examples/tasks"
	fi
	echo "the application of this tree's examples/tasks is ready in $T: tasks-db generation $(view tasks-db instance.generation) (was ${g1:-none}), tasks $(view tasks instance.generation) (was ${g2:-none})"
	;;
nx) shift; nx "$@" ;;
view) view "$2" "$3" ;;
wait-ready) wait_ready "$2" "$3" "$4" ;;
copy-out)
	g=$(view tasks-db instance.generation)
	hold tasks-db recovering; wait_held tasks-db
	m=$(mnt) || die "$m"
	tar -C "$m" --numeric-owner -cpf $RD/db-before.tar . || die "tar of $m"
	pg=$(tr -d '\n' <"$m/PG_VERSION")
	hold tasks-db none; wait_ready tasks-db "$g" 300
	echo "the database held, the files of its volume's data folder (Postgres $pg) copied ($(du -h $RD/db-before.tar | cut -f1)) as they were before the rotation, the hold lifted"
	;;
copy-back)
	g=$(view tasks-db instance.generation)
	hold tasks-db recovering; wait_held tasks-db
	m=$(mnt) || die "$m"
	find "$m" -mindepth 1 -delete && tar -C "$m" --numeric-owner -xpf $RD/db-before.tar || die "putting the files back into $m"
	hold tasks-db none
	echo "the database held, the files of its volume's data folder put back as they were before the rotation, the hold lifted"
	;;
rw)
	# rw NAME [SECS]: a new account NAME on the application, signed in; a project written and read
	# back; through its API from this node. Its password is made here and kept in a root-only folder.
	a=$(view tasks address)
	t=$(mktemp -d /run/oneapp-c-rw.XXXXXX) && cd "$t" || die "a folder"
	head -c 18 /dev/urandom | base64 | tr -d '/+=' >pw
	python3 -I -c 'import json,sys; p=open("pw").read().strip(); n=sys.argv[1]; json.dump({"username":n,"email":n+"@example.invalid","password":p}, open("reg.json","w")); json.dump({"username":n,"password":p}, open("login.json","w"))' "$2"
	u="http://[$a]:3456/api/v1"
	ok=0
	for i in $(seq "${3:-30}"); do
		if curl -fsS -m 20 -H 'Content-Type: application/json' -d @reg.json "$u/register" >/dev/null 2>&1 &&
			curl -fsS -m 20 -H 'Content-Type: application/json' -d @login.json "$u/login" | python3 -I -c 'import json,sys; open("tok","w").write(json.load(sys.stdin)["token"])' 2>/dev/null; then ok=1; break; fi
		sleep 1
	done
	[ $ok = 1 ] || { rm -rf "$t"; die "the application did not register and sign in $2: $(curl -sS -m 20 -H 'Content-Type: application/json' -d @login.json "$u/login" 2>&1 | head -c 200)"; }
	printf 'Authorization: Bearer %s\n' "$(cat tok)" >auth.h
	p=$(curl -fsS -m 20 -H @auth.h -H 'Content-Type: application/json' -X PUT -d "{\"title\":\"C $2\"}" "$u/projects" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["id"])') || { rm -rf "$t"; die "the project was not written"; }
	r=$(curl -fsS -m 20 -H @auth.h "$u/projects/$p" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["title"])')
	cd / && rm -rf "$t"
	[ "$r" = "C $2" ] || die "project $p read back as [$r]"
	echo "rw: account $2 registered and signed in; project $p written and read back"
	;;
probe-old)
	# The old version into a secret of the harness's own, file to file, then a job of the tenant
	# that tries it against the database (harness.py probe).
	t=$(mktemp -d /run/oneapp-c-probe.XXXXXX)
	nx secret reveal tasks-db password --tenant $T --version "$2" >"$t/p" 2>/dev/null
	nx secret set oneapp-c-old password=@"$t/p" --tenant $T >/dev/null || { rm -rf "$t"; die "the probe's secret"; }
	rm -rf "$t"
	python3 -I $RD/harness.py probe $T tasks-db "$(nx get workload tasks-db --tenant $T --field image)" vikunja vikunja oneapp-c-old >$RD/probe.json
	nx apply -f $RD/probe.json --tenant $T --no-wait >/dev/null || die "the probe's job"
	for _ in $(seq 180); do [ "$(view oneapp-probe instance.state)" = "done" ] && break; sleep 1; done
	nx logs workload oneapp-probe --tenant $T 2>/dev/null | grep '^probe:' | tail -1
	nx delete workload oneapp-probe --tenant $T >/dev/null 2>&1
	sleep 5
	nx delete secret oneapp-c-old --tenant $T >/dev/null 2>&1
	;;
scan)
	# scan T0 G1 G2: every value of root/home and root, looked for in the command and its output
	# (copied here), every generation's output of both workloads from G1 and G2 on as the API
	# serves it, the journal since T0, the arguments and environment of every process on the
	# host, and the node's folders; raw, and in base64 as the node protocol carries a value.
	S=$RD/scan t0=$2 from_db=$3 from_app=$4
	for w in tasks-db tasks; do
		[ $w = tasks-db ] && from=$from_db || from=$from_app
		now=$(view $w instance.generation)
		for g in $(seq "$from" "$now"); do nx logs workload $w --tenant $T --generation "$g" >"$S/logs.$w.$g" 2>&1; done
	done
	journalctl --since "@$t0" -o cat >"$S/journal.txt" 2>/dev/null
	ps -eww -o args >"$S/ps.txt"
	mkdir -p "$S/proc"
	for d in /proc/[0-9]*; do
		cat "$d/cmdline" >"$S/proc/${d#/proc/}.cmdline" 2>/dev/null
		cat "$d/environ" >"$S/proc/${d#/proc/}.environ" 2>/dev/null
	done
	V=$(mktemp -d /run/oneapp-c-values.XXXXXX)
	python3 -I $RD/harness.py values "$V" $T root
	python3 -I - "$V" "$S" /var/lib/nextgen /etc/nextgen /var/log /root /home /tmp /var/tmp <<'PY'
import base64, os, sys
vals = []
for fn in sorted(os.listdir(sys.argv[1])):
    if fn.endswith(".label"):
        continue
    v = open(os.path.join(sys.argv[1], fn), "rb").read()
    label = open(os.path.join(sys.argv[1], fn + ".label")).read().strip()
    pats = [v] + [base64.b64encode(v[o:o + (len(v) - o) // 3 * 3]) for o in range(3)]
    vals.append((label, [x for x in pats if len(x) >= 8]))
found = big = files = 0
for d in sys.argv[2:]:
    for root, _, names in os.walk(d):
        for name in names:
            p = os.path.join(root, name)
            try:
                if os.path.islink(p) or not os.path.isfile(p):
                    continue
                if os.path.getsize(p) > 1 << 30:
                    big += 1
                    print("not read, over 1 GiB: %s" % p)
                    continue
                data = open(p, "rb").read()
            except OSError:
                continue
            files += 1
            for label, pats in vals:
                if any(x in data for x in pats):
                    found += 1
                    print("found %s in %s" % (label, p))
print("scan: %d values looked for in %d places, %d files read, %d over 1 GiB not read; %d found" % (len(vals), len(sys.argv) - 2, files, big, found))
PY
	rm -rf "$V"
	;;
*) die "node.sh: no such step $1" ;;
esac
NODE
}

# ==== slice C ==== end ====

# ---- the server and the fake node ----------------------------------------------------------
if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./internal/cli/ && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m)"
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
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" --time-scale "$SCALE" >>"$A.out" 2>&1 &
NPID=$!
# The tenant as the documented install leaves it, with a gateway on another node: the fake node
# is sent no gateway, and the route's outcome is not waited for.
cat >"$WORK/first.json" <<'EOF'
{"changes": [
  {"op": "put", "kind": "domain", "name": "home", "fields": {"domain": "home.internal", "certificates": "cluster"}},
  {"op": "put", "kind": "gateway", "name": "home", "fields": {"node": "node-1", "address": "192.0.2.10", "sign_in_host": "sign-in.home.internal"}},
  {"op": "put", "kind": "tenant", "name": "home", "fields": {"gateway": "home"}}]}
EOF
nx 0 apply -f "$WORK/first.json" --tenant root --no-wait
nx 0 secret generate tasks-db password --tenant "$T"
nx 0 secret generate tasks secret --tenant "$T"

c_decl
if [ "${ONEAPP_C_STEPS:-}" = node ]; then
	# ONEAPP_C_STEPS=node: the node's steps alone, as for the break on a machine, where C.1s
	# would fail first on this computer and stop the script before the node is reached.
	say ""
	say "SKIP C.1s, C.2, C.1f, C.4, C.3f: ONEAPP_C_STEPS=node, the node's steps alone"
else
	c_stub
	c_fake
fi
c_machine

PASSED=1
say ""
say "credential.sh: every step that ran passed"
