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
#   B   backups pointed with one command: `nextgen backup target set` and `backup list`
#       (decision 5). B.4 and B.1f to B.3f on the fake node; B.1 to B.4 on two machines only
#       when OA_NODE_SSH and OA_TARGET_SSH are set (the block's own header says how).
#   R   yesterday's data by one command: `nextgen volume restore` (decision 7). Fake node for R.1,
#       R.4 to R.6 and R.8 to R.11; R.2, R.3 and R.7 on a real node from R_SSH (see the group),
#       SKIP without it.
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
ALL="X B R"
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

# ==== slice B: backups pointed with one command (begin) ====
# On this machine, with the fake node:
#   B.4  a target on this machine (loopback, localhost, this host's name, its address on the
#        default route) is refused in words that say why, and nothing is changed;
#   B.1f `backup target set` with a fake target folder (the fake node writes each backup there
#        by repository), the install's folder a temporary one (--etc), and a stand-in restic;
#        the address is in 192.0.2.0/24, an address of no machine, with --no-check, so nothing
#        is dialled;
#   B.2f the store's own settings the command wrote, read by the first line the store's backup
#        unit runs (nextgen-backup.service's ExecCondition); then the command run again changes
#        nothing;
#   B.3f `backup list` against the stand-in restic, which checks the repository and key it is
#        handed and lists three backups. The target is declared again by the harness at a
#        loopback address it listens on (restic's wrapper opens one connection first), since
#        `backup target set` refuses one (B.4).
# The credential and the authority are made here and die with the temporary folder.
#
# On two machines, B.1 to B.4 as the plan words them, only when both are set:
#   OA_NODE_SSH    a node installed from the bundle with data (slice I's install --data, or a
#                  volume group and restic as scripts/lose-the-machine.sh prepares them) and no
#                  backup target declared; root through sudo -n
#   OA_TARGET_SSH  an empty Ubuntu 24.04 amd64 machine for the target; root through sudo -n
#   OA_SSH_CONFIG  optional: the ssh configuration both aliases are read from
#   OA_TARGET_NAME optional: how the node reaches the target (default: its alias's HostName)
# The target is made by scripts/home-trial/backup-target.sh target up. The machines are left as
# the steps leave them: they are made for the run.
#
# What it relies on from nextgen, for B: `backup target set --address URL --credential FILE
# [--ca FILE] [--no-check] [--etc DIR]` and `backup list [--volume NAME] [--tenant T] [--etc DIR]`
# (internal/cli/backuptarget.go), with their words as the steps match them; `secret show`; the
# fake node's DIR/backup-target, a folder it writes each backup to as REPOSITORY.json.
if wants B; then
	step "B setup: a tenant with two volumes and a workload on the fake node, a fake target, an install's folder"
	ETC=$WORK/b-etc BT=$WORK/b-target BBIN=$WORK/b-bin CRED=$WORK/b-credential CA=$WORK/b-ca.pem PWF=$WORK/b-pw
	mkdir -p "$ETC" "$BT" "$BBIN"
	chmod 700 "$ETC"
	printf '%s\n' "$BT" >"$A/backup-target"
	printf 'NEXTGEN_SECRET_KEY=%s\n' "$D.secrets.key" >"$ETC/server.env"
	printf 'NEXTGEN_BACKUP_TARGET=\nNEXTGEN_RESTIC=%s\n' "$BBIN/restic" >"$ETC/backup.env"
	chmod 600 "$ETC/server.env" "$ETC/backup.env"
	cp -p "$ETC/backup.env" "$WORK/b-backup.env.before"
	# The stand-in restic: `version`, and `snapshots --json`, which records what it was handed
	# (the repository's location by its SHA-256 only, the key by its length, its arguments and
	# its environment) and prints snapshots.json.
	cat >"$BBIN/restic" <<'EOF'
#!/usr/bin/env bash
# A stand-in restic for scripts/one-application.sh, group B. It never stores a value it is handed.
here=${0%/*}
case ${1:-} in
version) echo "restic 0.17.3 compiled with go1.23 on a stand-in" ;;
snapshots)
	loc=$(cat /dev/fd/3) key=$(cat /dev/fd/4)
	h=$(printf '%s' "$loc" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-64)
	printf 'run argv=%s key=%s location=%s\n' "$*" "${#key}" "$h" >>"$here/log"
	env | sed 's/^/env /' >>"$here/log"
	cat "$here/snapshots.json"
	;;
*) echo "Fatal: the stand-in restic does only version and snapshots" >&2; exit 1 ;;
esac
EOF
	chmod 755 "$BBIN/restic"
	(umask 077 && printf 'cluster:%s\n' "$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n')" >"$CRED" && cut -d: -f2- "$CRED" | tr -d '\n' >"$PWF")
	PW=$(cat "$PWF")
	[ ${#PW} -ge 16 ] || fail "the test credential was not made"
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=one-application test authority" \
		-keyout "$WORK/b-ca.key" -out "$CA" 2>/dev/null || fail "openssl could not make a test authority"
	nx 0 apply -f "$(put_json b-tenant '{"changes":[{"op":"put","kind":"tenant","name":"b-app","fields":{"description":"made by scripts/one-application.sh"}}]}')" --tenant root
	nx 0 apply -f "$(put_json b-app '{"changes":[{"op":"put","kind":"volume","name":"b-db","fields":{"class":"pinned","size":"1Gi"}},{"op":"put","kind":"volume","name":"b-files","fields":{"class":"pinned","size":"1Gi"}},{"op":"put","kind":"workload","name":"b-w","fields":{"image":"docker.io/library/busybox:1.37","command":["sleep","3600"],"ports":[{"port":8080}],"mounts":[{"volume":"b-db","path":"/db"},{"volume":"b-files","path":"/files"}]}}]}')" --tenant b-app
	waitv 60 b-app b-w outcome.state converged
	say "b-w converged with volumes b-db and b-files in b-app; no backup target is declared"
	# nopw WHAT FILE...: no file holds the credential's password.
	nopw() {
		local what=$1 hits
		shift
		hits=$(grep -rlF -f "$PWF" "$@" 2>/dev/null)
		[ -z "$hits" ] || fail "the credential's password is in $what: $hits"
	}

	step "B.4 a target on this machine: refused, and nothing changed"
	OWN=$(python3 -I -c 'import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    s.connect(("192.0.2.1", 9))
    print(s.getsockname()[0])
except OSError:
    pass' 2>/dev/null)
	n=0
	for a in "https://127.0.0.1:8000/cluster" "https://localhost:8000/cluster" "https://[::1]:8000/cluster" "https://$(hostname):8000/cluster" ${OWN:+"https://$OWN:8000/cluster"}; do
		nx 1 backup target set --address "$a" --credential "$CRED" --ca "$CA" --etc "$ETC"
		need "is on this machine" "the refusal of a target on this machine"
		need "is lost with the machine" "the refusal of a target on this machine"
		need "nothing was changed" "the refusal of a target on this machine"
		[ "$n" = 0 ] && say "$OUT"
		n=$((n + 1))
	done
	nx 1 get backup_target default --tenant root
	as "$TOKEN_owner" any secret show backup-target --tenant root
	[ "$CODE" != 0 ] || fail "the secret backup-target was written: $OUT"
	[ ! -e "$ETC/backup.cred" ] && [ ! -e "$ETC/backup-ca.pem" ] && cmp -s "$ETC/backup.env" "$WORK/b-backup.env.before" || fail "a file in the install's folder was written: $(ls "$ETC")"
	say "$n addresses refused (loopback v4 and v6, localhost, this host's name${OWN:+, its address on the default route}); no backup_target, no secret backup-target, the install's folder as it was"
	say "PASS B.4 a target on the cluster's own machine is refused in words that say why"

	step "B.1f backup target set on the fake node: its plan, a backup of every volume at the fake target, no value of the credential"
	ADDR=https://192.0.2.10:8000/cluster
	BARGS="backup target set --address $ADDR --credential $CRED --ca $CA --no-check --etc $ETC"
	case "$BARGS" in *"$PW"*) fail "the command line holds the password" ;; esac
	# shellcheck disable=SC2086 # BARGS is words with no spaces in them
	nx 0 $BARGS
	say "$OUT" | cut -c1-160
	B1=$OUT
	for w in "the secret backup-target in root: version 1" "plan for root" "+ backup_target default (new)" "committed at index" \
		"backups go to $ADDR" "keep three things off this machine" "the root key, $D.secrets.key"; do
		need "$w" "backup target set's output"
	done
	case "$OUT" in *"$PW"*) fail "backup target set printed the password" ;; esac
	end=$((SECONDS + 60))
	until [ -s "$BT/root.b-app.b-db.json" ] && [ -s "$BT/root.b-app.b-files.json" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the fake target has no backup of each volume after 60 s: $(ls "$BT")"
		sleep 0.2
	done
	say "the fake target holds: $(grep -c . "$BT/writes" | tr -d ' ') backups written, of $(cut -d' ' -f1 "$BT/writes" | sort -u | tr '\n' ' ')"
	nopw "the store's folder, the server's output or the fake node's" "$D" "$D.out" "$D.err" "$A" "$A.out"
	h=$(grep -rlF -f "$PWF" "$ETC" | grep -vxF "$ETC/backup.cred")
	[ -z "$h" ] || fail "the password is in another file of the install's folder than backup.cred: $h"
	nx 0 secret show backup-target --tenant root
	say "$OUT"
	say "PASS B.1f on a fake node and a fake target: backup target set printed its plan, the fake node wrote a backup of each volume to the target, and no value of the credential is in the command, its output, the store's folder or a log"

	step "B.2f the store's own settings, read by the store's backup unit's first line"
	# The unit's ExecCondition first: when the command left the store's settings alone, this
	# prints the line the journal would hold.
	COND=$(sed -n 's/^ExecCondition=//p' "$ROOT/scripts/home-trial/nextgen-backup.service" | sed 's/\$\$/$/g')
	[ -n "$COND" ] || fail "nextgen-backup.service has no ExecCondition"
	CO=$(
		unset NEXTGEN_BACKUP_TARGET NEXTGEN_BACKUP_REPO
		set -a
		. "$ETC/backup.env"
		eval "$COND" 2>&1
	)
	CC=$?
	[ "$CC" = 0 ] || fail "the store's backup unit would skip its run (exit $CC): $CO"
	for w in "wrote $ETC/backup.cred (mode 0600)" "wrote $ETC/backup-ca.pem (mode 0644)" "wrote $ETC/backup.env (mode 0600)"; do
		case "$B1" in *"$w"*) ;; *) fail "backup target set's output lacks \"$w\": $B1" ;; esac
	done
	for l in "NEXTGEN_BACKUP_REPO=$ADDR/store" "NEXTGEN_BACKUP_CREDENTIAL=$ETC/backup.cred" "NEXTGEN_BACKUP_CA=$ETC/backup-ca.pem" "NEXTGEN_RESTIC=$BBIN/restic" "NEXTGEN_BACKUP_TARGET="; do
		grep -qxF "$l" "$ETC/backup.env" || fail "backup.env lacks the line $l: $(cat "$ETC/backup.env")"
	done
	cmp -s "$CA" "$ETC/backup-ca.pem" || fail "backup-ca.pem is not the authority given"
	cmp -s "$CRED" "$ETC/backup.cred" || fail "backup.cred is not the credential given"
	[ "$(ls -l "$ETC/backup.cred" | cut -c1-10)" = "-rw-------" ] || fail "backup.cred is not mode 0600: $(ls -l "$ETC/backup.cred")"
	say "backup.env: the store's repository $ADDR/store, the credential and the authority, its other lines kept; the unit's ExecCondition exits 0 on it"
	# shellcheck disable=SC2086 # as above
	nx 0 $BARGS
	need "the secret backup-target in root: as it is" "the second run"
	need "= backup_target default" "the second run's plan"
	need "unchanged: nothing to propose" "the second run"
	has "wrote " && fail "the second run wrote a file: $OUT"
	say "run again: the secret as it is, the plan unchanged, nothing committed, no file written"
	say "PASS B.2f on a fake node: the store's own backup settings name the same target, and the store's backup unit would run on them, with no file edited by hand; run again, the command changed nothing"

	step "B.3f backup list from the install's own settings, against the stand-in restic"
	python3 -I -c 'import os, socket, sys
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(16)
s.settimeout(120)
with open(sys.argv[1] + ".tmp", "w") as f:
    f.write(str(s.getsockname()[1]))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
while True:
    try:
        c, _ = s.accept()
        c.close()
    except socket.timeout:
        break' "$WORK/b-port" &
	LPID=$!
	i=0
	until [ -s "$WORK/b-port" ]; do i=$((i + 1)); [ $i -gt 100 ] && fail "the loopback listener did not start"; sleep 0.1; done
	LADDR=https://127.0.0.1:$(cat "$WORK/b-port")/cluster
	nx 0 apply -f "$(put_json b-target-lo "{\"changes\":[{\"op\":\"put\",\"kind\":\"backup_target\",\"name\":\"default\",\"fields\":{\"address\":\"$LADDR\",\"credential\":\"backup-target\"}}]}")" --tenant root
	sed "s|^NEXTGEN_BACKUP_REPO=.*|NEXTGEN_BACKUP_REPO=$LADDR/store|" "$ETC/backup.env" >"$ETC/backup.env.lo" && mv "$ETC/backup.env.lo" "$ETC/backup.env"
	I1=$(printf '1%.0s' $(seq 64)) I2=$(printf '2%.0s' $(seq 64)) I3=$(printf '3%.0s' $(seq 64))
	printf '[{"id":"%s","time":"2026-12-12T01:00:00Z","hostname":"nextgen","tags":["a"]},{"id":"%s","time":"2026-12-12T03:00:00Z","hostname":"nextgen","tags":["a"]},{"id":"%s","time":"2026-12-12T02:00:00Z","hostname":"nextgen","tags":["a"]}]\n' "$I1" "$I3" "$I2" >"$BBIN/snapshots.json"
	WANT_LOC=$(printf '%s' "rest:https://cluster:$PW@127.0.0.1:$(cat "$WORK/b-port")/cluster/root.b-app.b-db" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-64)
	: >"$BBIN/log"
	nx 0 backup list --volume b-db --tenant b-app --etc "$ETC"
	say "$OUT"
	[ "$(say "$OUT" | sed -n 1p)" = "volume root/b-app/b-db: 3 backups at the target, newest first" ] || fail "backup list's first line: $OUT"
	[ "$(say "$OUT" | sed -n '2,$p' | awk '{ print $1 " " $2 }' | tr '\n' ' ')" = "$I3 2026-12-12T03:00:00Z $I2 2026-12-12T02:00:00Z $I1 2026-12-12T01:00:00Z " ] ||
		fail "backup list does not give each identifier in full with its time, newest first: $OUT"
	grep -q "^run argv=snapshots --json key=64 location=$WANT_LOC\$" "$BBIN/log" || fail "restic was not handed the volume's repository with the credential, and a key of 64 hex digits: $(grep '^run' "$BBIN/log")"
	grep -qxF "env RESTIC_CACERT=$ETC/backup-ca.pem" "$BBIN/log" || fail "restic was not given the authority from backup.env"
	nopw "restic's arguments or environment" "$BBIN/log"
	case "$OUT" in *"$PW"*) fail "backup list printed the password" ;; esac
	nx 0 backup list --tenant b-app --etc "$ETC"
	say "$OUT"
	for w in "the store's own: 3 backups, the newest $I3 taken 2026-12-12T03:00:00Z" "volume root/b-app/b-db: 3 backups, the newest $I3" "volume root/b-app/b-files: 3 backups, the newest $I3"; do
		need "$w" "backup list with no volume"
	done
	kill "$LPID" 2>/dev/null
	wait "$LPID" 2>/dev/null
	say "PASS B.3f on a fake node and a stand-in restic: backup list --volume NAME prints each backup's identifier and time, newest first, reading the target from the cluster and the credential, authority and root key from the install's folder; restic is handed none of them in an argument or its environment"

	if [ -z "${OA_NODE_SSH:-}" ] || [ -z "${OA_TARGET_SSH:-}" ]; then
		for s in "B.1 backup target set on a node, with a real target" "B.2 the store's own backup at the target at its next run" "B.3 backup list --volume on a node" "B.4 on a node"; do
			say "SKIP $s: OA_NODE_SSH and OA_TARGET_SSH are not set (a node with data, and an empty machine for the target)"
		done
	else
		BSSH=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
		[ -n "${OA_SSH_CONFIG:-}" ] && BSSH=(-F "$OA_SSH_CONFIG" "${BSSH[@]}")
		onN() { ssh "${BSSH[@]}" "$OA_NODE_SSH" 'sudo -n bash -s'; } # a script on stdin, as root on the node
		putN() { ssh "${BSSH[@]}" "$OA_NODE_SSH" "sudo -n install -D -m $2 /dev/stdin $1"; } # putN PATH MODE <FILE
		RD=/root/one-application-b

		step "B on machines: the target made, the node checked, an application with two volumes"
		TNAME=${OA_TARGET_NAME:-$(ssh "${BSSH[@]}" -G "$OA_TARGET_SSH" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')}
		[ -n "$TNAME" ] || fail "no name for the target: set OA_TARGET_NAME"
		BTD=$WORK/b-target-dir
		BAK_TARGET_SSH=$OA_TARGET_SSH BAK_SSH_CONFIG=${OA_SSH_CONFIG:-} bash "$ROOT/scripts/home-trial/backup-target.sh" target up --dir "$BTD" --name "$TNAME" --yes >"$WORK/b-target-up.out" 2>&1 ||
			fail "backup-target.sh target up: $(tail -3 "$WORK/b-target-up.out")"
		grep '^PASS target up' "$WORK/b-target-up.out" | cut -c1-160
		TPORT=$(sed -n 's/^PORT=//p' "$BTD/target.env")
		RADDR=https://$TNAME:$TPORT/cluster
		putN $RD/credential 600 <"$BTD/credential" && putN $RD/ca.pem 644 <"$BTD/ca.pem" || fail "copying the credential and the authority to the node"
		OUT=$(onN 2>&1 <<'EOF'
nextgen status >/dev/null 2>&1 && echo status-ok
command -v restic >/dev/null && echo restic-ok
grep -q '^NEXTGEN_VOLUME_GROUP=.' /etc/nextgen/agent.env 2>/dev/null && echo vg-ok
nextgen get backup_target default --tenant root >/dev/null 2>&1 && echo target-there
EOF
		)
		need status-ok "the node: nextgen status as root"
		need restic-ok "the node: restic (install --data, slice I, installs it)"
		need vg-ok "the node: a volume group (install --data, slice I)"
		has target-there && fail "a backup target is declared on the node already: B needs one with none"
		BWL='{"op":"put","kind":"workload","name":"b-w","fields":{"image":"docker.io/library/postgres:17.12-alpine3.25","user":"70:70","memory":"64Mi","command":["sh","-c","date >/db/stamp && date >/files/stamp && exec sleep 1000000"],"mounts":[{"volume":"b-db","path":"/db"},{"volume":"b-files","path":"/files"}]}}'
		printf '%s\n' '{"changes":[{"op":"put","kind":"tenant","name":"b-app","fields":{"description":"made by scripts/one-application.sh"}}]}' | putN $RD/tenant.json 600 &&
			printf '{"changes":[{"op":"put","kind":"volume","name":"b-db","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"volume","name":"b-files","fields":{"class":"pinned","size":"64Mi"}},%s]}\n' "$BWL" | putN $RD/app.json 600 ||
			fail "copying the declarations to the node"
		OUT=$(printf 'set -e\nnextgen apply -f %s/tenant.json --tenant root --no-wait\nnextgen apply -f %s/app.json --tenant b-app --no-wait\n' $RD $RD | onN 2>&1) || fail "applying the application: $OUT"
		end=$((SECONDS + 300))
		until [ "$(printf 'nextgen view workload b-w --tenant b-app --field ready\n' | onN 2>/dev/null)" = ready ]; do
			[ "$SECONDS" -ge "$end" ] && fail "b-w is not ready after 300 s: $(printf 'nextgen view workload b-w --tenant b-app\n' | onN 2>&1 | tail -6)"
			sleep 3
		done
		say "the target answers at https on port $TPORT; the node has restic and a volume group; b-w is ready with b-db and b-files"

		step "B.1 backup target set on the node: its plan, then a backup of every volume at the target"
		T0=$(printf 'date +%%s\n' | onN)
		BCMDN="nextgen backup target set --address $RADDR --credential $RD/credential --ca $RD/ca.pem"
		case "$BCMDN" in *"$PW"*) fail "the command line holds the password" ;; esac
		OUT=$(printf '%s\n' "$BCMDN" | onN 2>&1)
		CODE=$?
		say "$OUT" | cut -c1-160
		[ "$CODE" = 0 ] || fail "backup target set exited $CODE"
		for w in "the target answers from this machine over HTTPS under the authority given" "plan for root" "+ backup_target default (new)" "committed at index" "backups go to $RADDR"; do
			need "$w" "backup target set's output"
		done
		RPW=$(cut -d: -f2- "$BTD/credential" | tr -d '\n')
		case "$OUT" in *"$RPW"*) fail "backup target set printed the password" ;; esac
		end=$((SECONDS + 300))
		while :; do
			VOUT=$(printf 'nextgen view volume b-db --tenant b-app\nnextgen view volume b-files --tenant b-app\n' | onN 2>&1)
			[ "$(say "$VOUT" | grep '^  newest ' | grep -vc 'none:')" = 2 ] && break
			[ "$SECONDS" -ge "$end" ] && fail "not every volume has a backup at the target after 300 s: $VOUT"
			sleep 5
		done
		say "$VOUT" | grep '^  newest ' | cut -c1-160
		LEAK=$({
			printf 'PW=%q\nT0=%q\n' "$RPW" "$T0"
			cat <<'EOF'
f=$(mktemp) && printf '%s' "$PW" >"$f"
a=$(grep -rlF -f "$f" /var/lib/nextgen /etc/nextgen 2>/dev/null | grep -vx /etc/nextgen/backup.cred | tr '\n' ' ')
b=$(journalctl --since "@$T0" -o cat --no-pager 2>/dev/null | grep -cF -f "$f")
rm -f "$f"
echo "files=${a:-none} journal=$b"
EOF
		} | onN 2>&1)
		[ "$LEAK" = "files=none journal=0" ] || fail "the credential's password is on the node outside backup.cred: $LEAK"
		say "the password: in no file under /var/lib/nextgen or /etc/nextgen but backup.cred, and in no journal line since the command"
		say "PASS B.1 backup target set, given an address, a credential file and an authority file, prints its plan and then every volume has a backup at the target; no value of the credential is in the command, its output or the store's log"

		step "B.2 the store's own backup at its next run"
		OUT=$(onN 2>&1 <<'EOF'
systemctl start nextgen-backup.service; echo "unit exit $?"
python3 -I -c 'import json; d = json.load(open("/var/lib/nextgen/server/backup.last")); print("last ok" if d.get("ok") else "last not ok: " + (d.get("error") or "")[:300])' 2>/dev/null || echo "last none"
nextgen backup list --tenant root 2>&1 | grep "^the store's own"
echo "journal: $(journalctl -u nextgen-backup.service -n 30 --no-pager -o cat | grep -v '^$' | tail -1)"
EOF
		)
		say "$OUT" | cut -c1-200
		has "last ok" && say "$OUT" | grep -q "^the store's own: [0-9]* backups*, the newest " ||
			fail "the store's own backup is not at the target: $(say "$OUT" | grep '^journal:')"
		say "PASS B.2 the store's own backup goes to the same target at its next run, with no file edited by hand"

		step "B.3 backup list --volume on the node"
		OUT=$(printf 'nextgen backup list --volume b-db --tenant b-app\n' | onN 2>&1) || fail "backup list exited non-zero: $OUT"
		say "$OUT"
		say "$OUT" | sed -n 1p | grep -q '^volume root/b-app/b-db: [0-9]* backups* at the target, newest first$' || fail "backup list's first line: $OUT"
		times=$(say "$OUT" | sed -n '2,$p' | awk '{ print $2 }')
		[ -n "$times" ] && [ "$times" = "$(say "$times" | sort -r)" ] || fail "the backups are not newest first: $OUT"
		NEWEST=$(say "$OUT" | sed -n 2p | awk '{ print $1 }')
		REC=$(printf 'nextgen view volume b-db --tenant b-app\n' | onN 2>&1 | sed -n 's/^  newest    \([0-9a-f]*\),.*/\1/p')
		case $NEWEST in "$REC"*) ;; *) fail "backup list's newest $NEWEST is not the cluster's record of the newest, $REC" ;; esac
		say "PASS B.3 backup list --volume NAME prints each backup's identifier and time, newest first, with no address, repository name or key file given"

		step "B.4 on the node: a target on the node's own machine"
		NIP=$(printf "hostname -I | awk '{ print \$1 }'\n" | onN)
		for a in "https://127.0.0.1:$TPORT/cluster" "https://$NIP:$TPORT/cluster"; do
			OUT=$(printf 'nextgen backup target set --address %s --credential %s/credential --ca %s/ca.pem\n' "$a" $RD $RD | onN 2>&1)
			CODE=$?
			[ "$CODE" = 1 ] && has "is on this machine" && has "nothing was changed" || fail "a target at the node's own address was not refused as on this machine (exit $CODE): $OUT"
		done
		[ "$(printf 'nextgen get backup_target default --tenant root --field address\n' | onN 2>&1)" = "$RADDR" ] || fail "the declared target changed"
		say "PASS B.4 a target on the cluster's own machine is refused in words that say why"
	fi
fi
# ==== slice B: backups pointed with one command (end) ====

# ==== slice R: yesterday's data, by one command (begin) ====
# `nextgen volume restore NAME... --from TIME|ID [--plan]` (decision 7). Here R runs its own
# server, which orders a backup of each volume every R_PERIOD seconds (NEXTGEN_BACKUP_PERIOD,
# default 3), and its own fake node, which writes each backup to a fake target folder and makes
# a volume from one by writing the backup's identifier into the volume's file. Tenant home
# holds volumes db and files and workloads pg (mounts db) and app (mounts files, calls pg).
# R.1, R.4, R.5 and R.6 run here; R.6 ends the command where a kill would, by the test hook
# NEXTGEN_TEST_RESTORE_EXIT, after the hold, after the delete, after the volumes are declared.
# Also here (plans/one-application.md, "Build log: one restore at a time"): R.10, the person's
# declaration after a restore plans and applies as no change; R.8 and R.9, two runs at once after
# a kill at the delete, to different times (one admitted, the other refused) and to the same
# time (both finish); R.11, the plan's lines for what a restore does not bring back. Workload pg
# runs secret db-pass for R.11.
# What the fake node cannot show: real bytes back, Postgres starting on them, a logical volume
# set aside. R.2 and R.3 show those on a real node, and print SKIP unless R_SSH is set:
#   R_SSH          the command that runs a shell as root on the node, given `bash -s`, where
#                  `nextgen` is on the PATH with an owner's credential and the application runs
#                  with its two volumes backed up (slices I and B)
#   R_VG           the node's volume group;  R_TENANT (home)
#   R_DB_VOLUME, R_FILES_VOLUME, R_DB_WORKLOAD   the database's volume, the second volume, and
#                  the database's workload
#   R_ROWS         a command run on the node that prints the application's rows, one a line
#   R_ADD, R_DEL   commands run on the node that add, and delete, the row whose text is $ROW
#   R_FILE         the file written in the second volume (restore-check.txt)
#   R_BACKUP_WAIT  seconds to wait for a backup of each volume after a write (900)
#   R_PSQL         for R.7: a command run on the node that runs psql in the database, one
#                  statement a line on its standard input, each its own transaction, rows printed
#                  one a line (psql -X -q -At); R.7 prints SKIP without it
# R.7 runs on the node after R.3: a writer adds a row stamped by Postgres every 50 ms while a
# backup of the database's volume is taken; after a restore to that backup, every row stamped at
# or before its stated time must be back (plans/one-application.md, "Build log: R, the check and
# its fix").
# R.4 and R.6 need controller:instances to fix a pinned volume declared again while its
# workload is held, on the node its instance is on (plans/one-application.md, "Build log: R").
if wants R; then
	step "R setup: a server with backups every few seconds, a fake node with a fake target"
	R_PERIOD=${R_PERIOD:-3}
	RD=$WORK/r-main RA=$WORK/r-fake RT=$WORK/r-target D0=$D
	mkdir -p "$RD" "$RA" "$RT"
	printf '%s\n' "$RT" >"$RA/backup-target"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=${R_PERIOD}s "$BIN" server --dir "$RD" --tokens "$TOK" --secret-key "$RD.secrets.key" --time-scale "$SCALE" >>"$RD.out" 2>>"$RD.err" &
	RPID=$!
	PID="$PID $RPID"
	i=0
	until [ -f "$RD/nextgen.addr" ]; do
		kill -0 "$RPID" 2>/dev/null || fail "R's server exited while starting: $(tail -3 "$RD.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "R's server not ready: $(tail -3 "$RD.err")"
		sleep 0.1
	done
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$RD/nextgen.addr")" --node "$NODE" --dir "$RA" \
		--time-scale "$SCALE" >>"$RA.out" 2>&1 &
	NPID="$NPID $!"
	D=$RD
	r_count() { local n=0; [ -f "$RT/writes" ] && n=$(grep -c "^root\.home\.$1 " "$RT/writes"); say "${n:-0}"; } # backups written of one volume
	r_more() { # r_more: until each volume has one more backup at the target than now
		local a b end=$((SECONDS + 10 * R_PERIOD + 30))
		a=$(r_count db) b=$(r_count files)
		until [ "$(r_count db)" -gt "$a" ] && [ "$(r_count files)" -gt "$b" ]; do
			[ "$SECONDS" -ge "$end" ] && fail "no new backup of db and files in $((10 * R_PERIOD + 30)) s: $(tail -3 "$RA.out")"
			sleep 0.1
		done
	}
	r_before() { # r_before VOLUME TIME: the newest backup at the target taken before TIME's second
		tr '{' '\n' <"$RT/root.home.$1.json" | sed -n 's/^"id":"\([0-9a-f]*\)","taken_at":"\([^"]*\)".*/\1 \2/p' |
			awk -v t="$(say "$2" | cut -c1-19)" 'substr($2, 1, 19) < t { id = $1 } END { print id }'
	}
	r_at() { # the store's last applied index, as decisions --from takes it
		local g
		nx 0 status --field generation
		g=$OUT
		nx 0 status --field applied
		say "$g.$OUT"
	}
	r_changesets() { nx 0 changesets --tenant home; say "$OUT" | wc -l | tr -d ' '; }
	r_vid() { nx 0 get volume "$1" --tenant home --field id; say "$OUT"; }
	r_named() { nx 0 list volume --tenant home; say "$OUT" | awk -v n="$1" '$1 == n' | wc -l | tr -d ' '; }
	r_hold() { nx 0 view workload "$1" --tenant home --field hold; say "$OUT"; }
	r_made() { # r_made FROM VOLUME: how many times VOLUME was made from a backup since index FROM
		nx 0 decisions --from "$1" --tenant home
		say "$OUT" | grep -c "controller:backups volume $2: volume home/$2: made from backup "
	}
	nx 0 apply -f "$(put_json r-root '{"changes":[{"op":"put","kind":"tenant","name":"home","fields":{"description":"made by scripts/one-application.sh"}},{"op":"put","kind":"backup_target","name":"default","fields":{"address":"https://backup.example.com/nextgen","credential":"backup-target"}}]}')" --tenant root
	printf 'nextgen' >"$WORK/r-cred.user"
	printf 'not-a-real-password' >"$WORK/r-cred.pass"
	nx 0 secret set backup-target "username=@$WORK/r-cred.user" "password=@$WORK/r-cred.pass" --tenant root
	rm -f "$WORK/r-cred.user" "$WORK/r-cred.pass"
	sleep 1.1
	T_EARLY=$(date -u +%Y-%m-%dT%H:%M:%SZ) # before either volume existed
	sleep 1.1
	BB=docker.io/library/busybox:1.37
	nx 0 secret generate db-pass password --tenant home # pg runs it, for R.11's secret line
	nx 0 apply -f "$(put_json r-home "{\"changes\":[{\"op\":\"put\",\"kind\":\"volume\",\"name\":\"db\",\"fields\":{\"class\":\"pinned\",\"size\":\"1Gi\"}},{\"op\":\"put\",\"kind\":\"volume\",\"name\":\"files\",\"fields\":{\"class\":\"pinned\",\"size\":\"1Gi\"}},{\"op\":\"put\",\"kind\":\"workload\",\"name\":\"pg\",\"fields\":{\"image\":\"$BB\",\"ports\":[{\"port\":5432}],\"mounts\":[{\"volume\":\"db\",\"path\":\"/var/lib/postgresql/data\"}],\"secrets\":[{\"secret\":\"db-pass\",\"field\":\"password\",\"path\":\"/run/secrets/db-password\"}]}},{\"op\":\"put\",\"kind\":\"workload\",\"name\":\"app\",\"fields\":{\"image\":\"$BB\",\"ports\":[{\"port\":8080}],\"calls\":[\"pg\"],\"mounts\":[{\"volume\":\"files\",\"path\":\"/files\"}]}}]}")" --tenant home
	waitv 60 home pg outcome.state converged
	waitv 60 home app outcome.state converged
	r_more
	r_more
	say "pg and app run; $(r_count db) backups of db and $(r_count files) of files at the fake target"

	step "R.1 the plan, for two volumes and a time"
	sleep 1.1
	T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	r_more # a backup of each after the time, so the newest at or before it is not the newest
	WANT_DB=$(r_before db "$T") WANT_FILES=$(r_before files "$T")
	[ -n "$WANT_DB" ] && [ -n "$WANT_FILES" ] || fail "the fake target holds no backup of db or files before $T"
	CS0=$(r_changesets) VDB0=$(r_vid db) VF0=$(r_vid files)
	nx 0 volume restore db files --tenant home --from "$T" --plan
	say "$OUT"
	need "volume db: backup $WANT_DB, taken 20"
	need "volume files: backup $WANT_FILES, taken 20"
	need "every write to db after then is lost"
	need "every write to files after then is lost"
	need "gap between the volumes' backups: "
	need "stops: workload app (mounts files at /files), held (recovering)"
	need "stops: workload pg (mounts db at /var/lib/postgresql/data), held (recovering)"
	need "set aside, never deleted: the present copy of db (volume $VDB0) on node $NODE"
	need "nothing is written: this is the plan (--plan)"
	[ "$(r_changesets)" = "$CS0" ] || fail "the plan wrote a changeset in home"
	[ "$(r_vid db)" = "$VDB0" ] && [ "$(r_vid files)" = "$VF0" ] || fail "the plan changed a volume"
	[ "$(r_hold pg)" = none ] && [ "$(r_hold app)" = none ] || fail "the plan held a workload"
	say "PASS R.1 volume restore --plan, for two volumes and a time, names the backup of each with its time and the gap between them, the workloads that stop, and what is lost; it changes nothing"

	step "R.2 and R.3 on a real node"
	if [ -n "${R_SSH:-}" ]; then
		for v in R_VG R_DB_VOLUME R_FILES_VOLUME R_DB_WORKLOAD R_ROWS R_ADD R_DEL; do
			eval "[ -n \"\${$v:-}\" ]" || fail "R_SSH is set and $v is not"
		done
		# The node's side, as root. Row A and file bytes "before" are written, a backup of each
		# volume taken after them, the time noted; then row A deleted, row B written, the file
		# rewritten; then the restore to the time.
		{
			printf 'T=%q VG=%q DBV=%q FV=%q PG=%q FILE=%q WAIT=%q\n' "${R_TENANT:-home}" "$R_VG" "$R_DB_VOLUME" "$R_FILES_VOLUME" "$R_DB_WORKLOAD" "${R_FILE:-restore-check.txt}" "${R_BACKUP_WAIT:-900}"
			printf 'r_rows() { %s\n}\nr_add() { %s\n}\nr_del() { %s\n}\n' "$R_ROWS" "$R_ADD" "$R_DEL"
			cat <<'NODE'
set -u
# The folder an instance sees at its mount path, and the one a backup holds: the filesystem's
# data folder (internal/agent/volume, DataDir), not its root, which holds lost+found.
mnt() { printf '%s/data' "$(findmnt -n -o TARGET "/dev/$VG/ngv-$(nextgen get volume "$1" --tenant "$T" --field id)")"; }
taken() { nextgen view volume "$1" --tenant "$T" | sed -n 's/^  newest    [0-9a-f]*, taken \([^ ,]*\).*/\1/p'; }
after() { local s; s=$(taken "$1"); [ -n "$s" ] && [ "$(date -u -d "$s" +%s)" -gt "$2" ]; }
K=restore-kept-$$ G=restore-gone-$$
ROW=$K r_add || { echo "FAIL adding row $K"; exit 1; }
printf 'before %s\n' "$$" >"$(mnt "$FV")/$FILE" || { echo "FAIL writing $FILE in $FV"; exit 1; }
sync
W=$(date -u +%s) end=$(($(date +%s) + WAIT))
until after "$DBV" "$W" && after "$FV" "$W"; do
	[ "$(date +%s)" -ge "$end" ] && { echo "FAIL no backup of $DBV and $FV after the writes in $WAIT s"; exit 1; }
	sleep 5
done
sleep 1
AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sleep 1
ROW=$K r_del || { echo "FAIL deleting row $K"; exit 1; }
ROW=$G r_add || { echo "FAIL adding row $G"; exit 1; }
printf 'after %s\n' "$$" >"$(mnt "$FV")/$FILE" || { echo "FAIL rewriting $FILE in $FV"; exit 1; }
sync
OLD_DB=$(nextgen get volume "$DBV" --tenant "$T" --field id) OLD_F=$(nextgen get volume "$FV" --tenant "$T" --field id)
nextgen volume restore "$DBV" "$FV" --tenant "$T" --from "$AT" >/tmp/r-restore.out 2>&1 || { echo "FAIL the restore exited $?"; cat /tmp/r-restore.out; exit 1; }
cat /tmp/r-restore.out
end=$(($(date +%s) + 600))
until [ "$(nextgen view workload "$PG" --tenant "$T" --field outcome.state)" = converged ]; do
	[ "$(date +%s)" -ge "$end" ] && { echo "FAIL $PG did not converge in 600 s after the lift"; exit 1; }
	sleep 2
done
end=$(($(date +%s) + 120))
until r_rows >/tmp/r-rows 2>/dev/null; do [ "$(date +%s)" -ge "$end" ] && break; sleep 2; done
grep -qx "$K" /tmp/r-rows || { echo "FAIL row $K, deleted after the time, is not back"; exit 1; }
grep -qx "$G" /tmp/r-rows && { echo "FAIL row $G, written after the time, is still there"; exit 1; }
[ "$(cat "$(mnt "$FV")/$FILE")" = "before $$" ] || { echo "FAIL $FILE in $FV reads: $(cat "$(mnt "$FV")/$FILE")"; exit 1; }
nextgen logs workload "$PG" --tenant "$T" --tail 200 >/tmp/r-pg.log
grep -q 'Skipping initialization' /tmp/r-pg.log || { echo "FAIL $PG's output lacks Skipping initialization"; exit 1; }
grep -q 'initdb' /tmp/r-pg.log && { echo "FAIL $PG ran initdb"; exit 1; }
echo "R.2 ok: row $K back, row $G gone, $FILE reads its bytes before the time, $PG started with no command"
lvs --noheadings -o lv_name "$VG" | tr -d ' ' >/tmp/r-lvs
grep -qx "ngv-aside-$OLD_DB" /tmp/r-lvs && grep -qx "ngv-aside-$OLD_F" /tmp/r-lvs || { echo "FAIL no ngv-aside-$OLD_DB and ngv-aside-$OLD_F in $VG"; exit 1; }
grep -q "is set aside on node .* as logical volume ngv-aside-$OLD_DB" /tmp/r-restore.out && grep -q 'kept until a person removes it' /tmp/r-restore.out || { echo "FAIL the command's last lines do not say where and how long"; exit 1; }
echo "R.3 ok: ngv-aside-$OLD_DB and ngv-aside-$OLD_F are in $VG"
NODE
		} >"$WORK/r-node.sh"
		ROUT=$($R_SSH bash -s <"$WORK/r-node.sh" 2>&1)
		say "$ROUT"
		say "$ROUT" | grep -q '^R\.2 ok' || fail "R.2 on the node: $(say "$ROUT" | grep '^FAIL' | head -1)"
		say "PASS R.2 the restore: a row deleted after the time is back, a row written after the time is gone, a file in the second volume has the bytes it had then, and Postgres starts with no command"
		say "$ROUT" | grep -q '^R\.3 ok' || fail "R.3 on the node: $(say "$ROUT" | grep '^FAIL' | head -1)"
		say "PASS R.3 the copy that was there is set aside on the node, and the command's last lines say where and how long it is kept"
	else
		say "SKIP R.2 (R_SSH is not set: a real node with the application, its two volumes backed up)"
		say "SKIP R.3 (R_SSH is not set: a real node with the application, its two volumes backed up)"
	fi

	step "R.7 on a real node: a backup's stated time is the instant its data is from"
	if [ -n "${R_SSH:-}" ] && [ -n "${R_PSQL:-}" ]; then
		# The node's side, as root. A writer adds a row stamped by Postgres (clock_timestamp())
		# every 50 ms, each its own transaction, while a backup of the database's volume is taken.
		# The rows are listed, the volume restored to that backup alone, and listed again: every
		# row stamped at or before the backup's stated time must be back. Before the fix the stated
		# time was restic's, 2 to 4 s after the snapshot, and 39 to 64 such rows were missing.
		{
			printf 'T=%q DBV=%q PG=%q WAIT=%q\n' "${R_TENANT:-home}" "$R_DB_VOLUME" "$R_DB_WORKLOAD" "${R_BACKUP_WAIT:-900}"
			printf 'r_psql() { %s\n}\n' "$R_PSQL"
			cat <<'NODE'
set -u
D=$(mktemp -d /run/r7.XXXXXX) || { echo "FAIL no folder for R.7"; exit 1; }
newest() { nextgen view volume "$DBV" --tenant "$T" | sed -n 's/^  newest    \([0-9a-f]*\), taken \([^ ,]*\).*/\1 \2/p'; }
stamps() { printf '%s\n' "SELECT to_char(t AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"') FROM restore_tick ORDER BY t;" | r_psql | grep -E '^[0-9]{4}-' | sort; }
printf '%s\n' "CREATE TABLE IF NOT EXISTS restore_tick (t timestamptz PRIMARY KEY DEFAULT clock_timestamp());" | r_psql >/dev/null || { echo "FAIL making restore_tick"; exit 1; }
set -- $(newest)
B0=${1:-none}
(while :; do echo 'INSERT INTO restore_tick DEFAULT VALUES;'; sleep 0.05; done | r_psql >/dev/null 2>&1) &
WP=$!
end=$(($(date +%s) + WAIT))
while :; do
	set -- $(newest)
	[ -n "${1:-}" ] && [ "$1" != "$B0" ] && break
	[ "$(date +%s)" -ge "$end" ] && { kill $WP; echo "FAIL no new backup of $DBV in $WAIT s with the writer running"; exit 1; }
	sleep 2
done
ID=$1 AT=$2
sleep 3
pkill -P $WP 2>/dev/null; kill $WP 2>/dev/null; wait $WP 2>/dev/null # the loop and psql, then their shell
sleep 1
stamps >"$D/before"
nextgen volume restore "$DBV" --only --tenant "$T" --from "$ID" >"$D/restore.out" 2>&1 || { echo "FAIL the restore exited $?"; cat "$D/restore.out"; exit 1; }
grep -q "volume $DBV: backup $ID, taken $AT;" "$D/restore.out" || { echo "FAIL the plan does not name backup $ID taken $AT, the time the store recorded"; cat "$D/restore.out"; exit 1; }
end=$(($(date +%s) + 600))
until [ "$(nextgen view workload "$PG" --tenant "$T" --field outcome.state)" = converged ]; do
	[ "$(date +%s)" -ge "$end" ] && { echo "FAIL $PG did not converge in 600 s after the lift"; exit 1; }
	sleep 2
done
end=$(($(date +%s) + 120))
until stamps >"$D/after" && [ -s "$D/after" ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 2; done
CUT=$(date -u -d "$AT" +%Y-%m-%dT%H:%M:%S.%6NZ)
awk -v c="$CUT" '$1 <= c' "$D/before" >"$D/at-or-before"
awk -v c="$CUT" '$1 > c' "$D/before" >"$D/later"
MISSING=$(comm -23 "$D/at-or-before" "$D/after" | wc -l | tr -d ' ')
BACK=$(comm -12 "$D/later" "$D/after" | wc -l | tr -d ' ')
echo "R.7: backup $ID, stated $AT; rows at or before it $(wc -l <"$D/at-or-before" | tr -d ' '), missing after the restore $MISSING; rows after it $(wc -l <"$D/later" | tr -d ' '), back after the restore $BACK (written between the stated time and the snapshot)"
[ "$MISSING" = 0 ] || { echo "FAIL $MISSING rows stamped at or before the backup's stated time are missing after the restore"; exit 1; }
[ -s "$D/at-or-before" ] || { echo "FAIL no row was written at or before the backup's stated time: the writer did not run"; exit 1; }
rm -rf "$D"
echo "R.7 ok"
NODE
		} >"$WORK/r7-node.sh"
		ROUT=$($R_SSH bash -s <"$WORK/r7-node.sh" 2>&1)
		say "$ROUT"
		say "$ROUT" | grep -q '^R\.7 ok' || fail "R.7 on the node: $(say "$ROUT" | grep '^FAIL' | head -1)"
		say "PASS R.7 a backup's stated time is the instant its data is from: after a restore to it, every row the database stamped at or before that time is back"
	else
		say "SKIP R.7 (R_SSH or R_PSQL is not set: a real node with the application, and a command that runs psql in its database)"
	fi

	step "R.4 the restore: held, made again, lifted, with no backup ordered between"
	r_more # it begins just after a backup of each, so none is due as it begins
	I0=$(r_at)
	nx 0 volume restore db files --tenant home --from "$T" --timeout 60s
	say "$OUT"
	HOLD=$(say "$OUT" | sed -n 's/^held at index \([0-9.]*\):.*/\1/p')
	LIFT=$(say "$OUT" | sed -n 's/^lifted at index \([0-9.]*\):.*/\1/p')
	case $HOLD in "" | 0.0) HOLD=$I0 ;; esac
	case $LIFT in "" | 0.0) LIFT=$(r_at) ;; esac
	need "restored in root/home:"
	need "kept until a person removes it on its node"
	VDB=$(r_vid db) VF=$(r_vid files)
	[ "$VDB" != "$VDB0" ] && [ "$VF" != "$VF0" ] || fail "db or files kept its identity: $VDB $VF"
	nx 0 decisions --from "$HOLD" --tenant home
	BAD=$(say "$OUT" | awk -v lift="${LIFT#*.}" '{ split($1, x, ".") } x[2] + 0 <= lift + 0 && /controller:backups/ && /orders (set )?run/')
	[ -z "$BAD" ] || fail "a backup was ordered between the hold ($HOLD) and the lift ($LIFT): $BAD"
	say "no backup ordered from the hold at $HOLD to the lift at $LIFT"
	for v in "db $VDB $VDB0 $WANT_DB" "files $VF $VF0 $WANT_FILES"; do
		set -- $v
		end=$((SECONDS + 10 * R_PERIOD + 30))
		while :; do
			nx 0 decisions --from "$LIFT" --tenant home
			# Its own run, or a set's run of volumes that names it (release 13), ordered by the lead.
			FIRST=$(say "$OUT" | awk -v v="$1" '/controller:backups/ && index($0, "volume home/" v ": orders run") { print; exit }
				/controller:backups/ && match($0, /orders set run [^ ]* on node [^ ]*, of volumes [^;[]*/) { s = substr($0, RSTART, RLENGTH)
					sub(/.*of volumes /, "", s); sub(/ +$/, "", s); if (index(", " s ",", ", " v ",")) { print; exit } }')
			[ -n "$FIRST" ] && break
			[ "$SECONDS" -ge "$end" ] && fail "no backup of $1 ordered after the lift"
			sleep 0.2
		done
		R=$(say "$FIRST" | sed -n 's/.* orders set run \([^ ]*\) on node .*/\1/p')
		if [ -n "$R" ]; then # the volume made again takes its result from the set's run
			until nx 0 decisions --from "$LIFT" --target "$2" && has "run $R made backup"; do
				[ "$SECONDS" -ge "$end" ] && fail "the first backup of $1 after the lift, set run $R, is not taken by the volume made again ($2): $OUT"
				sleep 0.2
			done
		else
			nx 0 decisions --from "$LIFT" --target "$2"
			has "${FIRST#* }" || fail "the first backup of $1 after the lift is not of the volume made again ($2): $FIRST"
		fi
		nx 0 decisions --from "$HOLD" --target "$3"
		{ has "orders run" || has "orders set run"; } && fail "a backup of the copy set aside ($3) was ordered after the hold: $OUT"
		[ "$(cat "$RA/volumes/$2")" = "$4" ] || fail "the fake node's $1 ($2) holds $(cat "$RA/volumes/$2"), not backup $4"
		say "the first backup of $1 after the lift is of $2, which the fake node made from backup $4: $FIRST"
	done
	say "PASS R.4 no backup is ordered between the hold and the lift, and the first backup after the lift is of the restored data"

	step "R.10 after a restore, the declaration as first applied plans and applies as no change"
	# from_backup is how a volume was first filled and is spent once it is made: the person's
	# declaration, which never named the backup the restore chose, is not a change of it.
	FB_DB=$(nx 0 get volume db --tenant home --field from_backup && say "$OUT")
	[ -n "$FB_DB" ] || fail "the restored db names no from_backup"
	nx 0 plan -f "$WORK/r-home.json" --tenant home
	say "$OUT"
	has "from_backup" && fail "the plan of the declaration as first applied changes from_backup of a restored volume: $OUT"
	CS0=$(r_changesets) I10=$(r_at) VDB=$(r_vid db) VF=$(r_vid files)
	GPG=$(nx 0 view workload pg --tenant home --field instance.generation && say "$OUT")
	nx 0 apply -f "$WORK/r-home.json" --tenant home
	say "$OUT"
	[ "$(r_changesets)" = "$CS0" ] || fail "applying the declaration as first applied wrote a changeset in home: $(nx 0 changesets --tenant home && say "$OUT" | tail -2)"
	[ "$(r_vid db)" = "$VDB" ] && [ "$(r_vid files)" = "$VF" ] || fail "applying the declaration changed a volume's identity"
	[ "$(nx 0 get volume db --tenant home --field from_backup && say "$OUT")" = "$FB_DB" ] || fail "applying the declaration changed db's from_backup"
	sleep 2
	[ "$(r_made "$I10" db)" = 0 ] && [ "$(r_made "$I10" files)" = 0 ] || fail "after the apply a volume was made again from a backup"
	[ "$(cat "$RA/volumes/$VDB")" = "$WANT_DB" ] || fail "the fake node's db ($VDB) holds $(cat "$RA/volumes/$VDB"), not backup $WANT_DB"
	[ "$(nx 0 view workload pg --tenant home --field instance.generation && say "$OUT")" = "$GPG" ] || fail "applying the declaration restarted pg"
	say "PASS R.10 after a restore, the plan of the declaration as first applied shows no change to the restored volumes' from_backup, and applying it writes nothing: no volume made again, none emptied, nothing restarted"

	step "R.5 a time before the oldest backup"
	CS0=$(r_changesets)
	nx 2 volume restore db files --tenant home --from "$T_EARLY"
	say "$OUT"
	need "refused, and nothing was written"
	need "volume db did not exist at "
	[ "$(r_changesets)" = "$CS0" ] || fail "a refused restore wrote a changeset in home"
	[ "$(r_hold pg)" = none ] && [ "$(r_hold app)" = none ] || fail "a refused restore held a workload"
	waitv 60 home pg outcome.state converged
	waitv 60 home app outcome.state converged
	say "PASS R.5 a time before the oldest backup is refused, and nothing stops"

	step "R.6 killed between the hold and the lift, then run again"
	export NEXTGEN_TEST_HOOKS=1
	for at in held deleted declared; do
		r_more
		sleep 1.1
		T2=$(date -u +%Y-%m-%dT%H:%M:%SZ)
		r_more
		I2=$(r_at) N0=$(r_named db)
		NEXTGEN_TEST_RESTORE_EXIT=$at
		export NEXTGEN_TEST_RESTORE_EXIT
		nx 9 volume restore db files --tenant home --from "$T2" --timeout 60s
		unset NEXTGEN_TEST_RESTORE_EXIT
		need "test hook: the command ends here, after $at, as if killed"
		[ "$(r_hold pg)" = recovering ] && [ "$(r_hold app)" = recovering ] || fail "after the kill at $at, pg or app is not held"
		nx 0 volume restore db files --tenant home --from "$T2" --timeout 60s
		say "$OUT"
		case $at in
		held) need "held already: app, pg" ;;
		deleted) need "an earlier run deleted it and stopped before it declared it again" ;;
		declared) need "an earlier run declared it again from this backup" ;;
		esac
		need "lifted at index "
		need "restored in root/home:"
		[ "$(r_named db)" = $((N0 + 1)) ] || fail "after the kill at $at and the second run, tenant home holds $(r_named db) volumes named db, want $((N0 + 1)): one made again"
		[ "$(r_made "$I2" db)" = 1 ] && [ "$(r_made "$I2" files)" = 1 ] || fail "after the kill at $at, db was made $(r_made "$I2" db) times and files $(r_made "$I2" files), want once each"
		[ "$(r_hold pg)" = none ] && [ "$(r_hold app)" = none ] || fail "after the second run, pg or app is still held"
		say "killed after $at: the second run finished the same restore; db and files were each made once"
	done
	unset NEXTGEN_TEST_HOOKS
	say "PASS R.6 killed between the hold and the lift, the command run again finishes the same restore and does not start a second"

	# r_two FROM1 FROM2: a restore of db and files killed just after its delete, then two runs at
	# once, to FROM1 and FROM2. Outputs in $WORK/r2-1.out and r2-2.out, exits in R2_1 and R2_2;
	# I2 is the index before, N0 the number of volumes named db then.
	r_two() {
		local p1 p2
		r_more
		I2=$(r_at) N0=$(r_named db)
		NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_RESTORE_EXIT=deleted
		export NEXTGEN_TEST_HOOKS NEXTGEN_TEST_RESTORE_EXIT
		nx 9 volume restore db files --tenant home --from "$1" --timeout 60s
		unset NEXTGEN_TEST_HOOKS NEXTGEN_TEST_RESTORE_EXIT
		need "test hook: the command ends here, after deleted, as if killed"
		NEXTGEN_TOKEN=$TOKEN_owner "$BIN" volume restore db files --tenant home --from "$1" --timeout 60s --dir "$D" >"$WORK/r2-1.out" 2>&1 &
		p1=$!
		NEXTGEN_TOKEN=$TOKEN_owner "$BIN" volume restore db files --tenant home --from "$2" --timeout 60s --dir "$D" >"$WORK/r2-2.out" 2>&1 &
		p2=$!
		wait "$p1"
		R2_1=$?
		wait "$p2"
		R2_2=$?
		say "run 1 (--from $1) exited $R2_1:" && sed 's/^/  | /' "$WORK/r2-1.out"
		say "run 2 (--from $2) exited $R2_2:" && sed 's/^/  | /' "$WORK/r2-2.out"
	}
	# r_once: one new volume of each name since r_two began, written once (its first revision),
	# made once from a backup, and no workload held.
	r_once() {
		local v
		[ "$(r_named db)" = $((N0 + 1)) ] || fail "tenant home holds $(r_named db) volumes named db, want $((N0 + 1)): one made again"
		for v in db files; do
			nx 0 get volume "$v" --tenant home --field rev
			case $OUT in *.1) ;; *) fail "volume $v is at revision $OUT: its declaration was written more than once, so both runs' declares were admitted" ;; esac
			[ "$(r_made "$I2" "$v")" = 1 ] || fail "$v was made $(r_made "$I2" "$v") times from a backup since $I2, want once"
		done
		[ "$(r_hold pg)" = none ] && [ "$(r_hold app)" = none ] || fail "pg or app is still held"
	}

	step "R.8 one restore at a time: after a kill at the delete, two runs at once to different times"
	r_more
	sleep 1.1
	TA=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	r_more
	sleep 1.1
	TB=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	r_more
	A_DB=$(r_before db "$TA") B_DB=$(r_before db "$TB")
	[ -n "$A_DB" ] && [ -n "$B_DB" ] && [ "$A_DB" != "$B_DB" ] || fail "no two backups of db before $TA and $TB: $A_DB $B_DB"
	r_two "$TA" "$TB"
	grep -q '^declared again at index ' "$WORK/r2-1.out" && grep -q '^declared again at index ' "$WORK/r2-2.out" &&
		fail "both runs' declares were admitted: $(grep -h '^declared again at index ' "$WORK/r2-1.out" "$WORK/r2-2.out" | tr '\n' ' ')"
	case "$R2_1 $R2_2" in
	"0 2") WIN=1 LOSE=2 WDB=$A_DB ;;
	"2 0") WIN=2 LOSE=1 WDB=$B_DB ;;
	*) fail "the two runs exited $R2_1 and $R2_2, want one 0 and one 2" ;;
	esac
	OUT=$(cat "$WORK/r2-$LOSE.out")
	need "nothing was written" "run $LOSE, refused"
	need "a restore of volume db is under way" "run $LOSE, refused"
	need "backup $WDB" "run $LOSE, refused"
	need "finishes it" "run $LOSE, refused"
	need "is refused until that restore has ended or been finished" "run $LOSE, refused"
	r_once
	VDB=$(r_vid db)
	[ "$(cat "$RA/volumes/$VDB")" = "$WDB" ] || fail "db ($VDB) was made from $(cat "$RA/volumes/$VDB"), not from backup $WDB of run $WIN, the one admitted"
	say "run $WIN was admitted and db came back from its backup $WDB; run $LOSE was refused with exit 2 and wrote nothing"
	say "PASS R.8 one restore at a time: after a kill at the delete, two runs at once to different times; one is admitted, the other is refused with exit 2 and nothing written, naming the restore under way, and each volume is declared once and made once, from the admitted run's backup"

	step "R.9 after a kill at the delete, two runs at once to the same time"
	r_more
	sleep 1.1
	TC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	r_more
	C_DB=$(r_before db "$TC")
	r_two "$TC" "$TC"
	[ "$R2_1" = 0 ] && [ "$R2_2" = 0 ] || fail "the two runs to the same time exited $R2_1 and $R2_2, want 0 and 0"
	grep -h ' at index 0\.0' "$WORK/r2-1.out" "$WORK/r2-2.out" && fail "a run printed index 0.0 for a change that wrote nothing"
	r_once
	VDB=$(r_vid db)
	[ "$(cat "$RA/volumes/$VDB")" = "$C_DB" ] || fail "db ($VDB) was made from $(cat "$RA/volumes/$VDB"), not from backup $C_DB"
	say "PASS R.9 after a kill at the delete, two runs at once to the same time both exit 0, neither prints an index for a change that wrote nothing, and each volume is declared once and made once"

	step "R.11 the plan says what a restore does not bring back"
	r_more
	sleep 1.1
	T11=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	r_more
	nx 0 secret generate db-pass password --tenant home
	waitv 60 home pg outcome.state converged
	nx 0 volume restore db files --tenant home --from "$T11" --plan
	say "$OUT"
	need "  not brought back:"
	need "    writes to each volume after its backup's time, as above"
	need "    the declarations: every volume, workload and secret stays as it is declared now"
	need "    secrets stay at the version each workload runs now: db-pass version 2 (run by pg; version 1 at the backup's time); a copy of a secret kept inside a restored volume, as a database keeps its own password, comes back as it was at the backup"
	need "    what the workloads keep outside these volumes"
	has "volumes not named" && fail "the plan of both volumes has a line for volumes not named: $OUT"
	nx 0 volume restore files --only --tenant home --from "$T11" --plan
	say "$OUT"
	need "    volumes not named: db, each as it is now"
	has "secrets stay" && fail "the plan of files, which no workload that runs a secret mounts, has the secrets line: $OUT"
	say "PASS R.11 the plan says what a restore does not bring back, with only the lines that apply: the declarations, the secrets the stopped workloads run and a copy kept in a volume, the volumes not named, and what is kept outside them"
	D=$D0
fi
# ==== slice R: yesterday's data, by one command (end) ====

PASSED=1
say ""
say "PASS one application: groups $WANT"
