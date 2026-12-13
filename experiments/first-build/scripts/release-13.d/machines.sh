#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2029,SC2034,SC2154 # A && B || fail on purpose; quoted for the machine; variables read by eval
# release-13.d/machines.sh: group X of plans/release-13.md, the early part of slice X: the two
# halves of a backup set together on real machines. The control plane orders the set (slice T1)
# and the agent freezes, snapshots and thaws it (slice T2), on a node installed by the pages,
# with the application of docs/an-application.md and its backup target on a second machine.
# Runnable alone, or as group X of scripts/release-13.sh:
#
#   bash scripts/release-13.d/machines.sh             every step, in order
#   bash scripts/release-13.d/machines.sh w h         some of them: 1.1 1.2 t 2 3 4 5.2 w 5.1 h
#
# It needs, from the environment or experiments/local.env, none of them printed:
#   X_NODE_SSH     the node: a fresh Ubuntu 24.04 amd64 machine, 2 CPUs, 2 GiB, a 20 GiB system
#                  disk and an empty second disk of 8 GiB; root through sudo -n
#   X_TARGET_SSH   the second machine, for the backup target: a fresh Ubuntu 24.04 amd64 machine
#   X_SSH_CONFIG   optional: the ssh configuration file both are read from
#   X_DISK         optional: the node's empty data disk for install --data (default /dev/sdb)
#   X_TARGET_NAME  optional: how the node reaches the target (default: its alias's HostName)
#   X_BUNDLE       optional: a bundle built already (scripts/first/bundle.sh); without it the
#                  script builds one from this tree
# Without X_NODE_SSH or X_TARGET_SSH it prints SKIP for each line, naming the variables, and
# exits 0. It refuses a node marked live (/etc/nextgen/live). It never creates, starts, stops or
# deletes a machine, and it leaves both as its steps leave them: give them back by deleting them.
#
# On the laptop it copies the bundle and itself to /var/tmp/nextgen-x1 on the node and runs
# itself there as root, one phase at a time (X_INSIDE=1, X_PHASE). The first run installs by the
# pages: `install`, then `install --data DISK` (getting-started.md step 1, an-application.md
# section 1), the example copied as the page says, its two secrets generated, and the
# application applied with no period declared (section 2). The target is made on the second
# machine by scripts/home-trial/backup-target.sh target up and declared on the node with
# `nextgen backup target set` (section 4). A later run on the same machines puts the bundle's
# binary in place of the installed one and restarts the server and the agent (not install's
# path, and it says so), so a changed bundle is tried on the same application: step w alone
# then needs steps 1.1 and 1.2 run before.
#
#   1.1  the plan of the application (apply --plan, then apply --wait) marks backup_every 1h and
#        backup_keep 336 as defaults on both volumes, and view volume reads every 1h, keep 336
#   1.2  backup target set: the first backup of both volumes is one set: both records name one
#        set and one time (newest_set, newest_at), view volume names the set, and at the target
#        both backups carry that time and the tag set=SET. Its other half: backup list, with no
#        --volume, prints one line for that set, with each volume's backup and no mark
#   X.t  the real control plane ordered the newest set and the real agent froze it: the agent's
#        journal prints the milliseconds frozen for that run, both backups at the target carry
#        one time and one set= tag, and one decision of controller:backups reads "orders set run"
#   2.1  backup now tasks-db: it prints the set's two volumes, each one's backup and one time at
#        or after the ask, which are the records' newest and newest_set, tagged at the target, and
#        the decision that ordered it names who asked; the seconds it took are printed
#   2.2  backup now --store: the path unit nextgen-backup-request.path starts the store's backup
#        unit, and the command prints the time and identifier backup.last then holds, which
#        backup list names as the store's newest; the script types no systemctl but to read
#   2.3  both workloads held (as X.h holds them, in a copy of the example): backup now tasks-db
#        exits 2 with P0526 naming the held workloads, and over 20 s no run is ordered and the
#        target and the records gain nothing; the hold is then lifted
#   3.1  a writer appends one counter to a file in tasks-db's data and then in tasks-files's, and
#        logs each pair's time outside both; backup now; more writes; the writer stopped; volume
#        restore of both to the time backup now printed (its plan says one instant, that set):
#        in the restored volumes each file holds 1 to N with no gap, the two counters are equal or
#        the first one ahead, every pair logged at or before the stated time is there, and the
#        writes after the backup are not
#   3.2  volume restore of tasks-db alone is refused, exit 2, naming tasks-files, and nothing is
#        written: the volume is the same and no workload is held
#   4.1  a changeset removes the server's call to its database and changes one setting
#        (tasks-nocall); its plan says the two volumes are no longer backed up together; the
#        server fails to start, and within the seconds printed problems lists R0119 naming
#        tasks-db, the changeset apply printed, who wrote it, and a time within the apply's seconds
#   4.2  the example applied again, so the call is declared again: R0119 ends lifted (its
#        decision), the server is ready and answers (an account registered through its API), and
#        a backup now is one set of both volumes
#   4.3  the call alone removed (tasks-nocall-only), the server left running: over 90 s it stays
#        ready on one generation and nothing opens; the script prints that this is what the
#        diagnosis does not see; the call is then declared again
#   5.2  the cost of a set's run at the default, for the page (slice M): two runs by backup now,
#        one at rest and one after writes through the application's API, each with the run's
#        seconds, the bytes added at the target, restic's largest memory (VmHWM, read every
#        0.1 s), the milliseconds frozen and each snapshot's room given and most used (lvs)
#   X.w  backup_every 1m declared on tasks-files (the set runs at the shortest, so tasks-db's plan
#        says it runs at the set's period); T2's writer (Tn.2) writes a counter to tasks-db's data
#        and then to tasks-files's, without pause; at the set's next run, both backups fetched:
#        the first counter equals the second or is one ahead
#   5.1  the node rebooted: both workloads ready again, a write to every volume succeeds (none
#        is frozen), and the next backup is one set
#   X.h  both workloads held (hold: recovering, by a changeset, as volume restore holds them):
#        no decision orders a run of either volume after the hold, and the target gains no
#        backup in over two periods; the hold lifted: both ready, and the next backup is one set
#   6.1  printed as SKIP: the script does not take the install or the target away; the machines
#        are made for the run and are given back by deleting them
# Steps 2, 3, 4 and 5.2 need 1.1 and 1.2 run before on the same machines; w and h then run at
# backup_every 1m on tasks-files, so they come after them.
#
# What it relies on from nextgen: `install`, `install --data`, `secret generate`, `apply -f FILE
# --plan|--wait`, `backup target set`, `get volume_backup NAME --field newest_set|newest_at|newest`,
# `get volume NAME --field id`, `view volume`, `view workload NAME --field ready|hold`,
# `decisions --from INDEX --target ID` and its reason "orders set run SHORT on node N, of volumes
# ...", the offline `backup list --repo PATH/NAME=URL` and `backup fetch --repo ... --id ID --to D`
# (each with --credential, --secret-key, --cacert), the repository name ADDRESS/root.home.NAME,
# the agent's dir /var/lib/nextgen/agent/volumes/ID/data, and the agent's line "backup run R of
# set S: N volumes frozen for M ms". For steps 2 to 5.2 also: `backup list --tenant T` (its line
# "the store's own: ..., the newest ID ..." and "  set S, taken T: V ID, V ID"); `backup now
# VOLUME --tenant T --timeout D` and its lines "asked for a backup now of ... at T (ask ...",
# "its backup set: ..., backed up together", "home/V: backup ID taken T in set S" and "one time: T,
# for every volume"; `backup now --store` and "the store's backup ID is at the target, taken T
# (backup.last)"; P0526's words; `volume restore NAME... --from TIME [--plan]` and its plan's
# "  one instant: every volume comes back from backup set S"; apply's lines "committed at index
# I" and "changeset C, ..."; `problems --tenant T` and R0119's line; `decisions --from I --tenant
# T --workload W --controller controller:diagnoses`; `view workload W --field
# diagnosis.code|diagnosis.line|instance.generation|address`; the agent's line "backup run R of
# V: done: backup ID, B bytes added of R read, N backups listed at the target, S s"; and the
# example's server answering /api/v1/register, /login and /projects on port 3456.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-x1
STEPS_ALL="1.1 1.2 t 2 3 4 5.2 w 5.1 h"
LINES="1.1 1.2 X.t 2.1 2.2 2.3 3.1 3.2 4.1 4.2 4.3 5.2 X.w 5.1 X.h 6.1"

# ---- the laptop's half ----
if [ "${X_INSIDE:-0}" != 1 ]; then
	WANT=""
	for a in "$@"; do
		case $a in
		X) WANT="$STEPS_ALL" ;;
		1.1 | 1.2 | t | 2 | 3 | 4 | 5.2 | w | 5.1 | h) WANT="$WANT $a" ;;
		*) say "usage: bash scripts/release-13.d/machines.sh [1.1|1.2|t|2|3|4|5.2|w|5.1|h]..." >&2; exit 2 ;;
		esac
	done
	WANT=${WANT:-$STEPS_ALL}
	wants() { case " $WANT " in *" $1 "*) return 0 ;; esac; return 1; }
	if [ -f "$ROOT/../local.env" ]; then
		for v in X_NODE_SSH X_TARGET_SSH X_SSH_CONFIG X_DISK X_TARGET_NAME X_BUNDLE; do
			eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
		done
	fi
	if [ -z "${X_NODE_SSH:-}" ] || [ -z "${X_TARGET_SSH:-}" ]; then
		for l in $LINES; do say "SKIP X $l: X_NODE_SSH and X_TARGET_SSH are not set: no machines (a node with an empty data disk, and a second machine for the target)"; done
		exit 0
	fi
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${X_SSH_CONFIG:-}" ] && SSHO=(-F "$X_SSH_CONFIG" "${SSHO[@]}")
	sn() { ssh "${SSHO[@]}" "$X_NODE_SSH" "$@"; }
	lfail() { say "FAIL in step \"$1\": $2" >&2; [ -n "${W:-}" ] && rm -rf "$W"; exit 1; }
	case $(sn uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	*) lfail setup "the node named by X_NODE_SSH does not answer, or is not amd64" ;;
	esac
	W=$(mktemp -d "${TMPDIR:-/tmp}/x1-machines.XXXXXX")
	if [ -n "${X_BUNDLE:-}" ]; then
		BUNDLE=$X_BUNDLE
		[ -f "$BUNDLE" ] || lfail setup "X_BUNDLE names no file"
	else
		BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --arch "$ARCH" --out "$W" 2>"$W/bundle.err" | tail -1)
		[ -f "$BUNDLE" ] || lfail setup "scripts/first/bundle.sh: $(tail -3 "$W/bundle.err")"
	fi
	sn "sudo -n mkdir -p $RD && sudo -n chown \$(id -u) $RD && rm -rf $RD/nextgen $RD/b.tar.gz" &&
		sn "cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" &&
		sn "cat >$RD/machines.sh" <"$0" || lfail setup "copying to the node"
	say "bundle $(basename "$BUNDLE") copied to the node named by X_NODE_SSH"
	# inside PHASE: the phase run on the node as root; its exit status.
	inside() { sn "sudo -n env X_INSIDE=1 X_PHASE=$1 X_DISK=${X_DISK:-/dev/sdb} bash $RD/machines.sh"; }
	inside setup || lfail setup "the node's setup failed, above"
	wants 1.1 && { inside 1.1 || lfail 1.1 "above"; }
	if wants 1.2; then
		say ""
		say "== 1.2 setup: the backup target on the second machine (backup-target.sh target up)"
		TNAME=${X_TARGET_NAME:-$(ssh "${SSHO[@]}" -G "$X_TARGET_SSH" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')}
		[ -n "$TNAME" ] || lfail 1.2 "no name for the target: set X_TARGET_NAME"
		BAK_TARGET_SSH=$X_TARGET_SSH BAK_SSH_CONFIG=${X_SSH_CONFIG:-} bash "$ROOT/scripts/home-trial/backup-target.sh" target up --dir "$W/target" --name "$TNAME" --yes >"$W/target-up.out" 2>&1 ||
			lfail 1.2 "backup-target.sh target up: $(tail -3 "$W/target-up.out")"
		grep '^PASS target up' "$W/target-up.out" | cut -c1-160
		TPORT=$(sed -n 's/^PORT=//p' "$W/target/target.env")
		{ sn "mkdir -p $RD/target && cat >$RD/target/credential && chmod 600 $RD/target/credential" <"$W/target/credential" &&
			sn "cat >$RD/target/ca.pem" <"$W/target/ca.pem" &&
			printf 'https://%s:%s/cluster\n' "$TNAME" "$TPORT" | sn "cat >$RD/target/address"; } || lfail 1.2 "copying the credential and the authority to the node"
		inside 1.2 || lfail 1.2 "above"
	fi
	wants t && { inside t || lfail X.t "above"; }
	wants 2 && { inside 2 || lfail 2.x "above"; }
	wants 3 && { inside 3 || lfail 3.x "above"; }
	wants 4 && { inside 4 || lfail 4.x "above"; }
	wants 5.2 && { inside 5.2 || lfail 5.2 "above"; }
	wants w && { inside w || lfail X.w "above"; }
	if wants 5.1; then
		say ""
		say "== 5.1 the node rebooted"
		b0=$(sn cat /proc/sys/kernel/random/boot_id)
		sn "sudo -n systemctl reboot" >/dev/null 2>&1
		end=$((SECONDS + 300))
		sleep 10
		until b1=$(sn cat /proc/sys/kernel/random/boot_id 2>/dev/null) && [ -n "$b1" ] && [ "$b1" != "$b0" ]; do
			[ $SECONDS -lt $end ] || lfail 5.1 "the node is not back over ssh 300 s after the reboot"
			sleep 5
		done
		say "   the node answers again, with a new boot"
		inside 5.1 || lfail 5.1 "above"
	fi
	wants h && { inside h || lfail X.h "above"; }
	say ""
	say "SKIP X 6.1 nothing is left on either machine that the script made: the script does not take the install, the application or the target away; the machines were made for this run, so give them back by deleting them"
	rm -rf "$W"
	say ""
	say "X: the steps ran: $WANT"
	exit 0
fi

# ---- on the node, as root, one phase ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
cd "$RD" || exit 1
B=$RD/nextgen ADIR=/var/lib/nextgen/agent BIN=/usr/local/bin/nextgen
STEP=${X_PHASE:-setup}
step() { STEP=$1; say ""; say "== $1"; }
note() { say "   $*"; }
pass() { say "PASS $*"; }
fail() { say "FAIL in step \"$STEP\": $*" >&2; exit 1; }
nx() { OUT=$("$BIN" "$@" 2>&1 </dev/null); CODE=$?; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
unq() { sed 's/^"\(.*\)"$/\1/'; }
vid() { "$BIN" get volume "$1" --tenant home --field id 2>/dev/null </dev/null | unq; }
# rec VOLUME FIELD: a field of the volume_backup record of the volume of that name now. A restore
# makes a new volume, and the old volume's record stays live under the same name, so `get
# volume_backup NAME` can give the old one: the record is the one whose volume is this volume.
rec() {
	local id r
	id=$(vid "$1")
	for r in $("$BIN" list volume_backup --tenant home 2>/dev/null </dev/null | awk -v n="$1" '$1 == n && $NF == "live" { print $2 }'); do
		[ "$("$BIN" get --id "$r" --field volume 2>/dev/null </dev/null | unq)" = "$id" ] || continue
		"$BIN" get --id "$r" --field "$2" 2>/dev/null </dev/null | unq
		return
	done
}
vf() { "$BIN" view workload "$1" --tenant root/home --field "$2" 2>/dev/null </dev/null; } # vf WORKLOAD FIELD
jl() { journalctl -u nextgen-agent.service -o cat --no-pager 2>/dev/null; }
VOLS="tasks-db tasks-files"
# waitset SECS: until both volumes' records name one set, the same, other than OLDSET, with one
# time; sets SET and SETAT.
waitset() {
	local end=$((SECONDS + $1)) s1 s2 a1 a2
	while :; do
		s1=$(rec tasks-db newest_set) s2=$(rec tasks-files newest_set)
		a1=$(rec tasks-db newest_at) a2=$(rec tasks-files newest_at)
		if [ -n "$s1" ] && [ "$s1" = "$s2" ] && [ "$s1" != "${OLDSET:-}" ] && [ -n "$a1" ] && [ "$a1" = "$a2" ]; then
			SET=$s1 SETAT=$a1
			return 0
		fi
		[ $SECONDS -lt $end ] || fail "the records of tasks-db and tasks-files do not name one new set with one time in $1 s: tasks-db: set \"$s1\" at $a1, failures $(rec tasks-db failures) $(rec tasks-db last_error); tasks-files: set \"$s2\" at $a2, failures $(rec tasks-files failures) $(rec tasks-files last_error)"
		sleep 2
	done
}
# waitready SECS: until both workloads are ready.
waitready() {
	local end=$((SECONDS + $1))
	until [ "$(vf tasks ready)" = ready ] && [ "$(vf tasks-db ready)" = ready ]; do
		[ $SECONDS -lt $end ] || return 1
		sleep 3
	done
}
# The target, read with the install's own credential, root key and authority, as a person with
# no cluster reads it (the offline commands).
KEYF=$(sed -n 's/^NEXTGEN_SECRET_KEY=//p' /etc/nextgen/server.env 2>/dev/null | tail -1)
KEYF=${KEYF:-/etc/nextgen/secrets.key}
taddr() { "$BIN" get backup_target default --tenant root --field address 2>/dev/null </dev/null | unq; }
off() { # off VERB VOLUME ARGS...: the offline backup command on the volume's repository
	local verb=$1 v=$2
	shift 2
	"$BIN" backup "$verb" --repo "root/home/$v=$(taddr)/root.home.$v" --credential /etc/nextgen/backup.cred --secret-key "$KEYF" \
		--cacert /etc/nextgen/backup-ca.pem --cache "$RD/rcache" "$@" </dev/null
}
tcount() { off list "$1" 2>/dev/null | sed -n 's/^volume [^:]*: \([0-9]*\) backups.*/\1/p'; }
# attarget SET: both volumes' newest backups at the target carry one time and the tag set=SET;
# sets TT (the time the target lists).
attarget() {
	local v id l t tt=""
	for v in $VOLS; do
		id=$(rec "$v" newest)
		[ -n "$id" ] || fail "volume $v's record names no newest backup"
		off list "$v" >"$RD/list-$v.out" 2>&1 || fail "the offline backup list of $v: $(tail -3 "$RD/list-$v.out")"
		l=$(grep "^  ${id:0:8} " "$RD/list-$v.out")
		[ -n "$l" ] || fail "the target does not list $v's newest backup ${id:0:8}: $(tail -3 "$RD/list-$v.out")"
		case "$l" in *"tags="*"set=$1"*) ;; *) fail "$v's backup ${id:0:8} at the target does not carry the tag set=$1: $l" ;; esac
		t=$(say "$l" | awk '{ print $2 }')
		[ -z "$tt" ] || [ "$t" = "$tt" ] || fail "the target lists the two backups at $tt and $t"
		tt=$t
	done
	TT=$tt
}
# later A B: whether time A is at or after time B (each as date -d reads it).
later() { awk -v a="$(date -d "$1" +%s.%N)" -v b="$(date -d "$2" +%s.%N)" 'BEGIN { exit !(a >= b) }'; }
# nowask TIMEOUT: backup now tasks-db, which must end 0 with both volumes in one set at one time,
# each backup its record's newest and the set its records' newest_set, at or after the ask, and
# with the tag at the target. Sets NSET, NAT (the one time), NASK (the ask's time), NSECS, and
# NID_tasks_db, NID_tasks_files; the output is in $RD/now.out.
nowask() {
	local t0=$SECONDS v l id s
	nx backup now tasks-db --tenant root/home --timeout "$1"
	NSECS=$((SECONDS - t0))
	say "$OUT" >"$RD/now.out"
	[ "$CODE" = 0 ] || fail "backup now tasks-db exited $CODE after $NSECS s: $(say "$OUT" | tail -5)"
	NASK=$(say "$OUT" | sed -n 's/^asked for a backup now of .* at \([^ ]*\) (ask .*/\1/p' | head -1)
	[ -n "$NASK" ] || fail "backup now printed no ask: $OUT"
	l=$(say "$OUT" | grep '^its backup set: ')
	case $l in *tasks-db*tasks-files*", backed up together" | *tasks-files*tasks-db*", backed up together") ;; *) fail "backup now does not name both volumes as one set: $OUT" ;; esac
	NAT=$(say "$OUT" | sed -n 's/^one time: \(.*\), for every volume$/\1/p')
	[ -n "$NAT" ] || fail "backup now printed no one time: $OUT"
	later "$NAT" "$NASK" || fail "the time printed, $NAT, is before the ask, $NASK"
	NSET=""
	for v in $VOLS; do
		l=$(say "$OUT" | grep "^home/$v: backup ")
		[ -n "$l" ] || fail "backup now printed no backup of $v: $OUT"
		id=$(say "$l" | awk '{ print $3 }') s=${l##* in set }
		[ "$id" = "$(rec "$v" newest)" ] || fail "$v's printed backup $id is not its record's newest $(rec "$v" newest)"
		case $l in *" taken $NAT in set "*) ;; *) fail "$v's line is not at the one time $NAT in a set: $l" ;; esac
		[ -z "$NSET" ] || [ "$s" = "$NSET" ] || fail "the two volumes are printed in two sets: $NSET and $s"
		NSET=$s
		[ "$(rec "$v" newest_set)" = "$s" ] || fail "$v's record names set $(rec "$v" newest_set), not $s"
	done
	attarget "$NSET"
}
# heldcopies: tasks-held and tasks-lift, copies of the example that set hold "recovering" and
# "none" on both workloads (X.h's tasks-x1-held and tasks-x1-lift, at the default period).
heldcopies() {
	local h
	for h in held:recovering lift:none; do
		[ -d "$RD/tasks-${h%%:*}" ] && continue
		cp -r "$RD/tasks" "$RD/tasks-${h%%:*}"
		sed -i "s|^    ready_within: \"60s\",\$|    ready_within: \"60s\",\\n    hold: \"${h#*:}\",|" "$RD/tasks-${h%%:*}/app.ts"
		[ "$(grep -c "hold: \"${h#*:}\"" "$RD/tasks-${h%%:*}/app.ts")" = 2 ] || fail "hold ${h#*:} was not declared on both workloads in tasks-${h%%:*}/app.ts"
	done
}
# waitheld SECS: until both workloads are held and neither is ready.
waitheld() {
	local end=$((SECONDS + $1))
	until [ "$(vf tasks hold)" = recovering ] && [ "$(vf tasks-db hold)" = recovering ] && [ "$(vf tasks ready)" != ready ] && [ "$(vf tasks-db ready)" != ready ]; do
		[ $SECONDS -lt $end ] || fail "the workloads are not held and stopped $1 s after the hold: tasks $(vf tasks hold) $(vf tasks ready), tasks-db $(vf tasks-db hold) $(vf tasks-db ready)"
		sleep 2
	done
}
# answers NAME: the application answers: a new account NAME registered and signed in through its
# API, from this node, which reaches its database; its password made here and never printed.
answers() {
	local a u t ok=1
	a=$(vf tasks address)
	[ -n "$a" ] || return 1
	u="http://[$a]:3456/api/v1" t=$(mktemp -d) || return 1
	python3 -I -c 'import json,sys,secrets; p=secrets.token_urlsafe(18); n=sys.argv[1]; json.dump({"username":n,"email":n+"@example.invalid","password":p}, open(sys.argv[2]+"/reg.json","w")); json.dump({"username":n,"password":p}, open(sys.argv[2]+"/login.json","w"))' "$1" "$t" &&
		curl -fsS -m 20 -H 'Content-Type: application/json' -d @"$t/reg.json" "$u/register" >/dev/null 2>"$t/err" &&
		curl -fsS -m 20 -H 'Content-Type: application/json' -d @"$t/login.json" "$u/login" >"$t/login.out" 2>>"$t/err" &&
		python3 -I -c 'import json,sys; t=json.load(open(sys.argv[1]))["token"]; open(sys.argv[2],"w").write("Authorization: Bearer "+t+"\n")' "$t/login.out" "$RD/auth-$1.h" && ok=0
	ANSWER_ERR=$(head -c 300 "$t/err" 2>/dev/null)
	rm -rf "$t"
	return $ok
}
# waitdiag SECS CODE: until tasks's diagnosis code reads CODE; the codes seen on the way in SEEN.
waitdiag() {
	local end=$((SECONDS + $1)) c
	SEEN=""
	while :; do
		c=$(vf tasks diagnosis.code)
		[ "$c" = "$2" ] && return 0
		case " $SEEN " in *" ${c:-none} "*) ;; *) SEEN="$SEEN ${c:-none}" ;; esac
		[ $SECONDS -lt $end ] || return 1
		sleep 1
	done
}
# ddecs FROM: controller:diagnoses' decisions on tasks from index FROM, in OUT.
ddecs() { nx decisions --from "$1" --tenant root/home --workload tasks --controller controller:diagnoses; }

case $STEP in
setup)
	step "setup: the install by the pages"
	[ -x "$B/install" ] || fail "no unpacked bundle in $B"
	if [ ! -f /etc/nextgen/agent.env ]; then
		"$B/install" >"$RD/install.out" 2>&1 || fail "install: $(tail -5 "$RD/install.out")"
		note "$(grep -m1 '^install: done' "$RD/install.out" | cut -c1-120)"
		"$B/install" --data "${X_DISK:-/dev/sdb}" >"$RD/install-data.out" 2>&1 || fail "install --data: $(tail -5 "$RD/install-data.out")"
		touch "$RD/installed-by-x1"
		note "$(grep -m1 'data:' "$RD/install-data.out" | sed 's/^ *//' | cut -c1-140)"
	elif [ -f "$RD/installed-by-x1" ]; then
		install -m 755 "$B/bin/nextgen" "$BIN.new" && mv -f "$BIN.new" "$BIN" || fail "putting the binary in place"
		install -m 644 "$B/lib/nextgen-agent.service" /etc/systemd/system/nextgen-agent.service || fail "putting the agent's unit in place"
		systemctl daemon-reload
		systemctl restart nextgen-server.service nextgen-agent.service || fail "restarting the server and the agent"
		end=$((SECONDS + 60))
		until "$BIN" status >/dev/null 2>&1; do [ $SECONDS -lt $end ] || fail "the server does not answer 60 s after its restart"; sleep 1; done
		note "the bundle's binary and agent unit put in place of the installed ones, and the server and the agent restarted (not install's path)"
	else
		fail "this machine holds an installation this script did not make"
	fi
	[ -d "$RD/tasks" ] || cp -r "$B/examples/tasks" "$RD/tasks" || fail "copying the example"
	for s in "tasks-db password" "tasks secret"; do
		# shellcheck disable=SC2086 # two words
		set -- $s # two words: the secret and its field
		"$BIN" secret show "$1" --tenant root/home >/dev/null 2>&1 </dev/null && continue
		nx secret generate "$1" "$2" --tenant root/home
		[ "$CODE" = 0 ] || fail "secret generate $s: $OUT"
	done
	note "release $(sed -n 's/^release //p' "$B/RELEASE"), commit $(sed -n 's/^commit //p' "$B/RELEASE" | cut -c1-12); $(restic version | cut -d' ' -f1-2); kernel $(uname -r); the example in $RD/tasks; its two secrets generated"
	;;

1.1)
	step "1.1 the application with no period declared"
	nx apply -f tasks/tasks.ts --tenant root/home --plan
	[ "$CODE" = 0 ] || fail "apply --plan: $OUT"
	say "$OUT" >"$RD/plan-1.1.out"
	for v in $VOLS; do
		blk=$(awk -v v="$v" '$0 ~ "^[+~=] volume "v"( |$)" { on = 1; next } on && /^[^ ]/ { on = 0 } on' "$RD/plan-1.1.out")
		say "$blk" | grep -qx '    backup_every (field [0-9]*) = 3600000    (default)' || fail "the plan of volume $v does not mark backup_every 3600000 (1h) a default: $(say "$blk" | head -20)"
		say "$blk" | grep -qx '    backup_keep (field [0-9]*) = 336    (default)' || fail "the plan of volume $v does not mark backup_keep 336 a default: $(say "$blk" | head -20)"
	done
	note "the plan of each volume: backup_every = 3600000 (default), backup_keep = 336 (default)"
	t0=$SECONDS
	nx apply -f tasks/tasks.ts --tenant root/home --wait
	say "$OUT" >"$RD/apply-1.1.out"
	[ "$CODE" = 0 ] || fail "apply --wait exited $CODE: $(say "$OUT" | tail -5)"
	note "apply --wait: $(say "$OUT" | tail -1 | cut -c1-140), $((SECONDS - t0)) s"
	for v in $VOLS; do
		nx view volume "$v" --tenant root/home
		need "backup    on, every 1h, keep 336" "view volume $v"
	done
	waitready 300 || fail "the application is not ready 300 s after the apply: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	pass "X 1.1 the application's two volumes read every 1h, keep 336, and the plan said both were defaults"
	;;

1.2)
	step "1.2 backup target set: the first backup of both volumes is one set"
	[ -s "$RD/target/address" ] || fail "no target files in $RD/target"
	"$BIN" get backup_target default --tenant root >/dev/null 2>&1 </dev/null && fail "a backup target is declared already: 1.2 needs a node with none"
	A=$(cat "$RD/target/address")
	nx backup target set --address "$A" --credential "$RD/target/credential" --ca "$RD/target/ca.pem"
	[ "$CODE" = 0 ] || fail "backup target set exited $CODE: $(say "$OUT" | tail -5)"
	need "+ backup_target default (new)" "backup target set"
	note "backup target set: $(say "$OUT" | grep -m1 'committed at index')"
	T0=$SECONDS
	OLDSET="" waitset 300
	note "both records: set $SET at $SETAT, $((SECONDS - T0)) s after the command"
	nx view volume tasks-db --tenant root/home
	need "backed up together with the volumes of its set:" "view volume tasks-db"
	set_line=$(say "$OUT" | grep 'backed up together with')
	case $set_line in *tasks-db*tasks-files* | *tasks-files*tasks-db*) ;; *) fail "view volume's set line does not name both volumes: $set_line" ;; esac
	note "view volume tasks-db: ${set_line# }"
	attarget "$SET"
	note "at the target: both backups at $TT, each tagged set=$SET"
	pass "X 1.2 backup target set: the first backup of both volumes is one set (records, view volume and the tags at the target)"
	nx backup list --tenant root/home
	say "$OUT" >"$RD/list-1.2.out"
	[ "$CODE" = 0 ] || fail "backup list exited $CODE: $(say "$OUT" | tail -5)"
	need "by backup set, newest first" "backup list"
	sl=$(say "$OUT" | grep -F "  set $SET, taken ")
	[ "$(say "$sl" | grep -c .)" = 1 ] || fail "backup list prints $(say "$sl" | grep -c .) lines for set $SET, want 1: $(say "$OUT" | tail -6)"
	for v in $VOLS; do
		id=$(rec "$v" newest)
		case $sl in *"$v ${id:0:8}"*) ;; *) fail "backup list's line for set $SET does not name $v's backup ${id:0:8}: $sl" ;; esac
	done
	case $sl in *"NOT one instant"* | *"not recorded"* | *"this store records"*) fail "backup list's line for set $SET is marked: $sl" ;; esac
	note "backup list: ${sl#  }" | cut -c1-200
	pass "X 1.2 and backup list prints one line for it: set $SET, with each volume's backup and no mark"
	;;

t)
	step "X.t the real control plane ordered the set, and the real agent froze it"
	OLDSET="" waitset 10
	line=$(jl | grep -F "backup run $SET of set $SET: 2 volumes frozen for" | tail -1)
	[ -n "$line" ] || fail "the agent's journal has no line of the two volumes frozen for run $SET: $(jl | grep -F "$SET" | tail -3)"
	MS=$(say "$line" | sed -n 's/.* frozen for \([0-9]*\) ms.*/\1/p')
	attarget "$SET"
	n=0 dec=""
	for v in $VOLS; do
		d=$("$BIN" decisions --from 1.0 --target "$(vid "$v")" 2>/dev/null </dev/null | grep -F " orders set run ${SET: -8} ")
		[ -n "$d" ] && n=$((n + $(say "$d" | grep -c .))) dec=$d
	done
	[ "$n" = 1 ] || fail "$n decisions of controller:backups order set run ${SET: -8}, want 1"
	case $dec in *"controller:backups"*"of volumes tasks-db, tasks-files"* | *"controller:backups"*"of volumes tasks-files, tasks-db"*) ;; *) fail "the decision does not order the run of both volumes: $dec" ;; esac
	note "agent: ${line#*"backup run $SET of set $SET: "}" | cut -c1-200
	note "decision: $(say "$dec" | sed 's/ \[.*//' | cut -c1-160)"
	note "at the target: both backups at $TT, tagged set=$SET; the store's records at $SETAT"
	pass "X X.t the real control plane ordered it and the real agent froze it: the agent's journal prints the milliseconds frozen for that run ($MS ms), both backups at the target carry one time and one set= tag, and the control plane's decision reads \"orders set run\""
	;;

2)
	step "2.1 backup now tasks-db"
	[ -n "$(taddr)" ] || fail "no backup target is declared: run step 1.2 first"
	waitready 300 || fail "the application is not ready: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	OLD=$(rec tasks-db newest_set)
	nowask 5m
	[ "$NSET" != "$OLD" ] || fail "backup now printed set $NSET, the set before the ask"
	n=0 dec=""
	for v in $VOLS; do
		d=$("$BIN" decisions --from 1.0 --target "$(vid "$v")" 2>/dev/null </dev/null | grep -F " orders set run ${NSET: -8} ")
		[ -n "$d" ] && n=$((n + $(say "$d" | grep -c .))) dec=$d
	done
	[ "$n" = 1 ] || fail "$n decisions of controller:backups order set run ${NSET: -8}, want 1"
	case $dec in *"for a backup now asked by "*) ;; *) fail "the decision that ordered set run ${NSET: -8} does not name who asked: $dec" ;; esac
	say "$OUT" | sed 's/^/     /' | cut -c1-170
	note "decision: $(say "$dec" | sed 's/ \[.*//' | sed 's/.*controller:backups //' | cut -c1-170)"
	note "at the target: both backups at $TT, tagged set=$NSET"
	pass "X 2.1 backup now tasks-db prints both volumes, one time and each identifier, in the seconds printed ($NSECS s, from the ask at $NASK to one time $NAT, set $NSET)"

	step "2.2 backup now --store"
	note "the path unit: $(systemctl is-enabled nextgen-backup-request.path 2>&1) and $(systemctl is-active nextgen-backup-request.path 2>&1) (read, not typed by a person)"
	REQ=/var/lib/nextgen/server/backup.request
	[ -e "$REQ" ] && fail "backup.request is beside the store before the ask"
	since=$(date +%s)
	T0=$SECONDS
	nx backup now --store --timeout 10m
	S22=$((SECONDS - T0))
	say "$OUT" >"$RD/now-store.out"
	[ "$CODE" = 0 ] || fail "backup now --store exited $CODE after $S22 s: $(say "$OUT" | tail -5); the store's backup unit: $(journalctl -u nextgen-backup.service --since "@$since" -o cat --no-pager 2>/dev/null | tail -3)"
	ask=$(say "$OUT" | sed -n "s/^asked for the store's own backup, by .* at \([^:]*:[^:]*:[^:]*\): backup.request .*/\1/p")
	l=$(say "$OUT" | grep "^the store's backup .* is at the target, taken .* (backup.last)$")
	SID=$(say "$l" | awk '{ print $4 }') SAT=$(say "$l" | sed -n 's/.* taken \(.*\) (backup.last)$/\1/p')
	[ -n "$SID" ] && [ -n "$SAT" ] && [ -n "$ask" ] || fail "backup now --store printed no ask, identifier or time: $OUT"
	later "$SAT" "$ask" || fail "the store's backup was taken at $SAT, before the ask at $ask"
	[ -e "$REQ" ] && fail "backup.request is still beside the store after the backup"
	ran=$(journalctl -u nextgen-backup.service --since "@$since" -o cat --no-pager 2>/dev/null | grep -c .)
	[ "$ran" -gt 0 ] || fail "the store's backup unit wrote nothing to its journal since the ask"
	nx backup list --tenant root/home
	sl=$(say "$OUT" | grep "^the store's own: ")
	case $sl in *"newest ${SID:0:8}"*) ;; *) fail "backup list does not name the store's backup ${SID:0:8} as its newest: $sl" ;; esac
	say "$(cat "$RD/now-store.out")" | sed 's/^/     /' | cut -c1-170
	note "backup list: ${sl}" | cut -c1-170
	pass "X 2.2 backup now --store prints the store's backup time and identifier, with no systemctl typed (${SID:0:12} taken $SAT, $S22 s; the path unit started the store's backup unit, which took the request)"

	step "2.3 with the workloads held, backup now is refused"
	heldcopies
	nx apply -f tasks-held/tasks.ts --tenant root/home --no-wait
	[ "$CODE" = 0 ] || fail "applying the hold: $OUT"
	HIDX=$(say "$OUT" | sed -n 's/.*committed at index \([0-9.]*\).*/\1/p' | tail -1)
	[ -n "$HIDX" ] || fail "no commit index in the hold's output: $OUT"
	waitheld 120
	ndb=$(tcount tasks-db) nfi=$(tcount tasks-files) odb=$(rec tasks-db newest) ofi=$(rec tasks-files newest)
	[ -n "$ndb" ] && [ -n "$nfi" ] || fail "listing the target"
	T0=$SECONDS
	nx backup now tasks-db --tenant root/home --timeout 60s
	say "$OUT" >"$RD/now-held.out"
	[ "$CODE" = 2 ] || fail "backup now under the hold exited $CODE after $((SECONDS - T0)) s, want 2: $(say "$OUT" | tail -5)"
	need "error[P0526] a backup of " "backup now under the hold"
	need "tasks-db cannot be taken now: every workload that mounts it is held (tasks-db)" "backup now under the hold"
	need "tasks-files cannot be taken now: every workload that mounts it is held (tasks)" "backup now under the hold"
	sleep 20
	for v in $VOLS; do
		d=$("$BIN" decisions --from "$HIDX" --target "$(vid "$v")" 2>/dev/null </dev/null | grep -E ' orders (set )?run ')
		[ -z "$d" ] || fail "a run was ordered after the hold: $d"
	done
	mdb=$(tcount tasks-db) mfi=$(tcount tasks-files)
	[ "$mdb" = "$ndb" ] && [ "$mfi" = "$nfi" ] || fail "the target gained a backup after the refused ask: tasks-db $ndb to $mdb, tasks-files $nfi to $mfi"
	[ "$(rec tasks-db newest)" = "$odb" ] && [ "$(rec tasks-files newest)" = "$ofi" ] || fail "a record took a new backup after the refused ask"
	say "$OUT" | grep -F 'error[P0526]' | sed 's/^/     /' | cut -c1-170
	note "held at index $HIDX; refused in $((SECONDS - T0 - 20)) s; 20 s after it no decision orders a run, and the target lists $mdb and $mfi, as before"
	nx apply -f tasks-lift/tasks.ts --tenant root/home --no-wait
	[ "$CODE" = 0 ] || fail "lifting the hold: $OUT"
	waitready 300 || fail "the application is not ready 300 s after the lift: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	pass "X 2.3 with the workloads held, backup now is refused [backup-now], and no backup is at the target after it (exit 2, P0526 naming tasks-db and tasks; the hold then lifted)"
	;;

3)
	step "3.1 the writer across both volumes, a backup now, more writes, then volume restore of both to that backup"
	[ -n "$(taddr)" ] || fail "no backup target is declared: run step 1.2 first"
	waitready 300 || fail "the application is not ready: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	DB=$(vid tasks-db) FI=$(vid tasks-files)
	LA=$ADIR/volumes/$DB/data/x3-log LB=$ADIR/volumes/$FI/data/x3-log TL=$RD/x3-timeline
	[ -d "${LA%/*}" ] && [ -d "${LB%/*}" ] || fail "the volumes' data folders are not at $ADIR/volumes/ID/data"
	rm -f "$LA" "$LB" "$TL"
	# Tn.2's writer, appending: one counter to a file in the first volume, then the second, each
	# write synced, with no pause; each pair's time logged outside both volumes once both are written.
	cat >"$RD/writer3.py" <<'EOF'
import os, sys, time
a, b, tl = sys.argv[1:4]
fa = os.open(a, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
fb = os.open(b, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
out = open(tl, "a", buffering=1)
n = 0
while True:
    n += 1
    s = b"%d\n" % n
    os.write(fa, s)
    os.fsync(fa)
    os.write(fb, s)
    os.fsync(fb)
    out.write("%d %.6f\n" % (n, time.time()))
EOF
	systemctl stop nextgen-x3-writer >/dev/null 2>&1
	systemctl reset-failed nextgen-x3-writer >/dev/null 2>&1
	systemd-run -q --unit nextgen-x3-writer python3 -I "$RD/writer3.py" "$LA" "$LB" "$TL" || fail "starting the writer"
	sleep 3
	[ -s "$TL" ] || { systemctl stop nextgen-x3-writer; fail "the writer writes nothing"; }
	nowask 5m
	sleep 5
	systemctl stop nextgen-x3-writer
	NF=$(tail -1 "$TL" | awk '{ print $1 }')
	NT=$(awk -v t="$(date -d "$NAT" +%s.%N)" '$2 <= t { n = $1 } END { print n + 0 }' "$TL")
	note "backup now: set $NSET, one time $NAT, in $NSECS s; the writer logged $NT pairs at or before that time and $NF in all; its longest pause: $(awk 'NR > 1 && $2 - p > m { m = $2 - p } { p = $2 } END { printf "%.3f", m }' "$TL") s"
	[ "$NT" -gt 0 ] && [ "$NF" -gt "$NT" ] || fail "the writer logged $NT pairs before the backup and $NF in all"
	nx volume restore tasks-db tasks-files --tenant root/home --from "$NAT" --plan
	say "$OUT" >"$RD/restore-plan-3.1.out"
	[ "$CODE" = 0 ] || fail "volume restore --plan exited $CODE: $(say "$OUT" | tail -5)"
	need "  one instant: every volume comes back from backup set $NSET, taken " "the restore's plan"
	note "the plan: $(say "$OUT" | grep -m1 '  one instant: ' | sed 's/^ *//' | cut -c1-160)"
	T0=$SECONDS
	nx volume restore tasks-db tasks-files --tenant root/home --from "$NAT" --timeout 10m
	say "$OUT" >"$RD/restore-3.1.out"
	[ "$CODE" = 0 ] || fail "volume restore exited $CODE after $((SECONDS - T0)) s: $(say "$OUT" | tail -5)"
	S31=$((SECONDS - T0))
	waitready 300 || fail "the application is not ready 300 s after the restore: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	S31R=$((SECONDS - T0))
	DB2=$(vid tasks-db) FI2=$(vid tasks-files)
	[ "$DB2" != "$DB" ] && [ "$FI2" != "$FI" ] || fail "a volume is the one that was there before the restore: tasks-db $DB to $DB2, tasks-files $FI to $FI2"
	RA=$ADIR/volumes/$DB2/data/x3-log RB=$ADIR/volumes/$FI2/data/x3-log
	[ -s "$RA" ] && [ -s "$RB" ] || fail "a restored volume holds no x3-log: $RA $RB"
	for f in "$RA" "$RB"; do
		awk '$1 != NR { exit 1 } END { exit NR == 0 }' "$f" || fail "$f does not hold 1 to N with no gap: $(awk '$1 != NR { print NR": "$0; exit }' "$f")"
	done
	ca=$(tail -1 "$RA") cb=$(tail -1 "$RB")
	note "restored in $S31 s, ready $S31R s after the command began; tasks-db holds 1 to $ca (written first), tasks-files 1 to $cb (written second)"
	[ "$cb" -gt "$ca" ] && fail "the second counter $cb is ahead of the first $ca by $((cb - ca)): the volumes did not come back from one instant"
	[ "$ca" = "$cb" ] || [ "$ca" = "$((cb + 1))" ] || fail "the first counter $ca is ahead of the second $cb by $((ca - cb)), more than the writer's one step"
	[ "$cb" -ge "$NT" ] || fail "pairs at or before the stated time are not back: the writer logged $NT by then, and tasks-files holds $cb"
	[ "$ca" -lt "$NF" ] || fail "tasks-db holds $ca, every write the writer made: the writes after the backup are there"
	pass "X 3.1 the writer of Tn.2 across both volumes, a backup now, more writes, then volume restore of both to that backup: the counters are equal or one apart, and every pair at or before the stated time is back ($ca and $cb; $NT pairs by the time stated, $NF written; the restore in $S31 s)"

	step "3.2 volume restore of tasks-db alone"
	T=$(rec tasks-db newest_at) DB=$(vid tasks-db)
	[ -n "$T" ] || fail "tasks-db's record names no newest backup"
	nx volume restore tasks-db --tenant root/home --from "$T"
	say "$OUT" >"$RD/restore-3.2.out"
	[ "$CODE" = 2 ] || fail "volume restore of tasks-db alone exited $CODE, want 2: $(say "$OUT" | tail -5)"
	need "refused, and nothing was written" "volume restore of tasks-db alone"
	need "tasks-files" "volume restore of tasks-db alone"
	need "--only" "volume restore of tasks-db alone"
	[ "$(vid tasks-db)" = "$DB" ] || fail "tasks-db is another volume after the refusal"
	[ "$(vf tasks hold)" = none ] && [ "$(vf tasks-db hold)" = none ] || fail "a workload is held after the refusal: tasks $(vf tasks hold), tasks-db $(vf tasks-db hold)"
	note "$(say "$OUT" | head -1 | cut -c1-200)"
	pass "X 3.2 volume restore of tasks-db alone is refused, naming tasks-files (exit 2; the volume the same and nothing held)"
	;;

4)
	step "4.1 a changeset removes the server's call to its database and changes one setting"
	# tasks-nocall: the call removed and one setting changed, so the server starts again;
	# tasks-nocall-only: the call removed and nothing else (4.3).
	for c in nocall nocall-only; do
		[ -d "$RD/tasks-$c" ] && continue
		cp -r "$RD/tasks" "$RD/tasks-$c"
		sed -i '/^    calls: \[database\],$/d' "$RD/tasks-$c/app.ts"
		[ $c = nocall ] && sed -i 's|VIKUNJA_DATABASE_MAXIDLECONNECTIONS: "4"|VIKUNJA_DATABASE_MAXIDLECONNECTIONS: "3"|' "$RD/tasks-$c/app.ts"
		grep -q 'calls:' "$RD/tasks-$c/app.ts" && fail "the call was not removed in tasks-$c/app.ts"
	done
	grep -q 'MAXIDLECONNECTIONS: "3"' "$RD/tasks-nocall/app.ts" || fail "the setting was not changed in tasks-nocall/app.ts"
	waitready 300 || fail "the application is not ready: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	[ -z "$(vf tasks diagnosis.code)" ] || fail "tasks has $(vf tasks diagnosis.code) open before the step"
	nx apply -f tasks-nocall/tasks.ts --tenant root/home --plan
	say "$OUT" >"$RD/plan-4.1.out"
	[ "$CODE" = 0 ] || fail "apply --plan: $OUT"
	sp=$(say "$OUT" | grep -m1 'are no longer backed up together')
	case $sp in *tasks-db*tasks-files* | *tasks-files*tasks-db*) ;; *) fail "the plan does not say tasks-db and tasks-files are no longer backed up together: $(say "$OUT" | head -40)" ;; esac
	note "the plan: $(say "$sp" | sed 's/^ *//' | cut -c1-170)"
	G0=$(vf tasks instance.generation)
	B1=$(date -u +%Y-%m-%dT%H:%M:%S)
	nx apply -f tasks-nocall/tasks.ts --tenant root/home --no-wait
	E1=$(date -u +%Y-%m-%dT%H:%M:%S)
	T0=$SECONDS
	[ "$CODE" = 0 ] || fail "apply: $OUT"
	CS=$(say "$OUT" | sed -n 's/^changeset \([^,]*\),.*/\1/p') IX=$(say "$OUT" | sed -n 's/.*committed at index \([0-9.]*\).*/\1/p' | tail -1)
	[ -n "$CS" ] && [ -n "$IX" ] || fail "apply printed no changeset or index: $OUT"
	note "changeset $CS at index $IX, written between $B1 and $E1"
	waitdiag 300 R0119 || fail "R0119 is not open on tasks $((SECONDS - T0)) s after the changeset; codes seen:$SEEN; tasks ready: $(vf tasks ready); $(vf tasks diagnosis.line | cut -c1-200)"
	S41=$((SECONDS - T0))
	[ "$(vf tasks instance.generation)" != "$G0" ] || fail "tasks's generation is still $G0: the server did not start again"
	nx problems --tenant root/home
	say "$OUT" >"$RD/problems-4.1.out"
	pl=$(say "$OUT" | grep '^R0119 workload tasks, ')
	[ -n "$pl" ] || fail "problems lists no R0119 on tasks: $OUT"
	case $pl in *"removed its declared call to tasks-db;"*) ;; *) fail "R0119 does not name tasks-db: $pl" ;; esac
	case $pl in *", and changeset $CS, written by "*) ;; *) fail "R0119 does not name changeset $CS: $pl" ;; esac
	BY=$(say "$pl" | sed -n "s/.*, and changeset $CS, written by \(.*\) at [^ ]*, removed its declared call to tasks-db;.*/\1/p")
	AT=$(say "$pl" | sed -n "s/.*, and changeset $CS, written by .* at \([^ ]*\), removed its declared call to tasks-db;.*/\1/p")
	[ -n "$BY" ] && [ -n "$AT" ] || fail "R0119 does not name who wrote the changeset, and when: $pl"
	AT19=$(say "$AT" | cut -c1-19)
	{ [ "$B1" = "$AT19" ] || [ "$B1" \< "$AT19" ]; } && { [ "$AT19" = "$E1" ] || [ "$AT19" \< "$E1" ]; } ||
		fail "R0119 says the changeset was written at $AT, outside the apply's seconds $B1 to $E1"
	FAILING=$(say "$pl" | sed -n 's/^R0119 workload tasks, open since [^:]*:[^:]*:[^:]*: tasks is failing (\(R0[0-9]*\): .*/\1/p')
	note "problems: $(say "$pl" | cut -c1-260)"
	note "codes on tasks before R0119:$SEEN; the server's generation $G0 to $(vf tasks instance.generation)"
	pass "X 4.1 a changeset removes the server's call to its database and changes one setting, so the server starts again; its plan says the two volumes are no longer backed up together: the server fails to start, and within the seconds printed problems lists R0119 naming the database, that changeset, who wrote it and when ($S41 s; in place of ${FAILING:-a code}; written by $BY at $AT)"

	step "4.2 the call declared again"
	nx apply -f tasks/tasks.ts --tenant root/home --no-wait
	[ "$CODE" = 0 ] || fail "apply: $OUT"
	IX2=$(say "$OUT" | sed -n 's/.*committed at index \([0-9.]*\).*/\1/p' | tail -1)
	[ -n "$IX2" ] || fail "apply printed no index: $OUT"
	T0=$SECONDS
	end=$((SECONDS + 120))
	while :; do
		ddecs "$IX2"
		has "its call to tasks-db, removed by changeset $CS, is declared again; R0119 ends" && break
		[ $SECONDS -lt $end ] || fail "no decision ends R0119 as lifted 120 s after the call was declared again: $(say "$OUT" | tail -5 | cut -c1-200)"
		sleep 2
	done
	note "decision: $(say "$OUT" | grep -m1 'is declared again; R0119 ends' | sed 's/ \[.*//' | cut -c1-170)"
	waitready 300 || fail "the application is not ready 300 s after the call was declared again: tasks $(vf tasks ready); $(vf tasks diagnosis.line | cut -c1-200)"
	waitdiag 120 "" || fail "a diagnosis is open on tasks after it is ready: $(vf tasks diagnosis.line | cut -c1-200)"
	S42=$((SECONDS - T0))
	ok=0
	for i in 1 2 3 4 5 6 7 8 9 10; do answers "x3-a42-$i" && { ok=1; break; }; sleep 3; done
	[ $ok = 1 ] || fail "the application does not answer: no account registered and signed in through its API: $ANSWER_ERR"
	note "the application answers: an account registered and signed in through its API, $((SECONDS - T0)) s after the apply"
	nowask 5m
	note "backup now: set $NSET, one time $NAT, both volumes, in $NSECS s"
	pass "X 4.2 the call declared again: R0119 ends lifted, the application answers, and the next backup is one set ($S42 s to ready with nothing open; set $NSET by backup now)"

	step "4.3 the call removed with the server left running"
	G0=$(vf tasks instance.generation) I0=$(vf tasks instance.id)
	nx apply -f tasks-nocall-only/tasks.ts --tenant root/home --no-wait
	[ "$CODE" = 0 ] || fail "apply: $OUT"
	IX3=$(say "$OUT" | sed -n 's/.*committed at index \([0-9.]*\).*/\1/p' | tail -1)
	CS3=$(say "$OUT" | sed -n 's/^changeset \([^,]*\),.*/\1/p')
	[ -n "$IX3" ] || fail "apply printed no index: $OUT"
	end=$((SECONDS + 90))
	while [ $SECONDS -lt $end ]; do
		r=$(vf tasks ready) c=$(vf tasks diagnosis.code) g=$(vf tasks instance.generation)
		[ "$r" = ready ] || fail "tasks turned \"$r\" after the call alone was removed"
		[ -z "$c" ] || fail "$c opened on tasks after the call alone was removed: $(vf tasks diagnosis.line | cut -c1-200)"
		[ "$g" = "$G0" ] || fail "tasks started again, generation $G0 to $g, though only its call was removed"
		sleep 3
	done
	ddecs "$IX3"
	has "opens " && fail "controller:diagnoses opened something on tasks after the call alone was removed: $OUT"
	if answers "x3-a43"; then aw="an account was still registered through its API"; else aw="registering an account through its API failed: $(say "$ANSWER_ERR" | head -1 | cut -c1-100)"; fi
	note "changeset $CS3 at index $IX3 removed the call alone; over 90 s tasks stayed ready on generation $G0 and nothing opened; $aw"
	pass "X 4.3 the call removed with the server left running: it stays ready and nothing opens, and the script prints that this is what the diagnosis does not see"
	say "NOT SEEN by R0119, in the plan's words: an application that stays ready while its requests fail: its port still answers, so nothing opens until it is started again and fails. The diagnosis reads the store alone: no lookup and no dropped connection on the node is read."
	nx apply -f tasks/tasks.ts --tenant root/home --no-wait
	[ "$CODE" = 0 ] || fail "declaring the call again: $OUT"
	waitready 120 || fail "the application is not ready after the call was declared again"
	note "the call declared again"
	;;

5.2)
	step "5.2 the cost of a set's run at the default, for the page (slice M)"
	[ -n "$(taddr)" ] || fail "no backup target is declared: run step 1.2 first"
	waitready 300 || fail "the application is not ready: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	for v in $VOLS; do
		nx view volume "$v" --tenant root/home
		need "backup    on, every 1h, keep 336" "view volume $v"
	done
	# costrun LABEL: one set's run by backup now, with a sampler every 0.1 s of restic's largest
	# resident memory (VmHWM) and each snapshot's room (lvs); the figures in COST_LABEL.
	costrun() {
		local smp=$RD/cost-$1.smp mx rkb sl secs b r bytes=0 read=0 vs="" ms
		: >"$smp"
		(
			while :; do
				for p in $(pgrep -x restic); do
					awk -v p="$p" '/^VmHWM:/ { print "restic", p, $2 }' "/proc/$p/status" 2>/dev/null
				done
				lvs --noheadings --units b --nosuffix -o lv_name,lv_size,data_percent -S 'lv_name=~^ngsnap-' 2>/dev/null | awk 'NF >= 2 { print "snap", $1, $2, ($3 == "" ? 0 : $3) }'
				sleep 0.1
			done
		) >>"$smp" 2>/dev/null &
		local spid=$!
		nowask 5m
		sleep 0.5
		kill "$spid" 2>/dev/null
		wait "$spid" 2>/dev/null
		rkb=$(awk '$1 == "restic" && $3 > m { m = $3 } END { print m + 0 }' "$smp")
		sl=$(awk '$1 == "snap" { if ($3 > g[$2]) g[$2] = $3; u = $3 * $4 / 100; if (u > m[$2]) m[$2] = u } END { for (k in g) printf "%s %.0f %.0f\n", k, g[k], m[k] }' "$smp")
		ms=$(jl | grep -F "backup run $NSET of set $NSET: " | sed -n 's/.* frozen for \([0-9]*\) ms.*/\1/p' | tail -1)
		for v in $VOLS; do
			l=$(jl | grep -E "backup run $NSET of ([^ ]*/)?$v: done: " | tail -1)
			[ -n "$l" ] || fail "the agent's journal has no line of $v's run $NSET done"
			b=$(say "$l" | sed -n 's/.*: done: backup [^,]*, \([0-9]*\) bytes added of \([0-9]*\) read, .*/\1/p')
			r=$(say "$l" | sed -n 's/.*: done: backup [^,]*, \([0-9]*\) bytes added of \([0-9]*\) read, .*/\2/p')
			secs=$(say "$l" | sed -n 's/.* backups listed at the target, \([0-9.]*\) s (restic .*/\1/p')
			bytes=$((bytes + ${b:-0})) read=$((read + ${r:-0}))
			vs="$vs${vs:+; }$v $(awk -v b="${b:-0}" 'BEGIN { printf "%.1f KiB", b / 1024 }') added of $(awk -v b="${r:-0}" 'BEGIN { printf "%.1f MiB", b / 1048576 }') read in ${secs:-?} s"
		done
		[ -n "$sl" ] || sl="none seen (every snapshot stood less than one sample)"
		sl=$(say "$sl" | sed "s/^ngsnap-$(vid tasks-db) /tasks-db /; s/^ngsnap-$(vid tasks-files) /tasks-files /" | awk 'NF == 3 { printf "%s%s %.0f MiB given, %.1f MiB most used", (NR > 1 ? "; " : ""), $1, $2 / 1048576, $3 / 1048576; next } { printf "%s", $0 }')
		res="backup now $NSECS s; $vs; added at the target $(awk -v b=$bytes 'BEGIN { printf "%.1f KiB", b / 1024 }') in all; frozen ${ms:-?} ms; restic's largest resident memory $(awk -v k="$rkb" 'BEGIN { printf "%.1f MiB", k / 1024 }'); snapshots: $sl"
		printf -v "COST_$1" '%s' "$res"
		note "$1: $res"
	}
	costrun rest
	# Writes through the application: a project with 200 tasks, by a new account, through its API.
	answers x3-m52 || fail "the application does not answer: $ANSWER_ERR"
	a=$(vf tasks address) u=""
	u="http://[$a]:3456/api/v1"
	p=$(curl -fsS -m 20 -H @"$RD/auth-x3-m52.h" -H 'Content-Type: application/json' -X PUT -d '{"title":"x3 cost"}' "$u/projects" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["id"])') || fail "the project was not written"
	nw=0
	for i in $(seq 200); do
		curl -fsS -m 20 -o /dev/null -H @"$RD/auth-x3-m52.h" -H 'Content-Type: application/json' -X PUT -d "{\"title\":\"task $i of the cost run, with a few more words to give it some size\",\"description\":\"$(head -c 600 /dev/urandom | base64 | tr -d '\n')\"}" "$u/projects/$p/tasks" && nw=$((nw + 1))
	done
	[ "$nw" = 200 ] || fail "$nw of 200 tasks were written through the application's API"
	note "written through the application's API: one project and $nw tasks, each with 800 bytes of description"
	costrun writes
	pass "X 5.2 the cost of a backup at the new default, from slice M, printed for the page (at rest: $COST_rest. After writes: $COST_writes)"
	;;

w)
	step "X.w T2's writer across the application's two volumes, at a period shortened for the test"
	[ -n "$(taddr)" ] || fail "no backup target is declared: run step 1.2 first"
	if [ ! -d "$RD/tasks-x1" ]; then
		cp -r "$RD/tasks" "$RD/tasks-x1"
		sed -i 's|volume("tasks-files", { class: "pinned", size: "1Gi" })|volume("tasks-files", { class: "pinned", size: "1Gi", backup_every: "1m" })|' "$RD/tasks-x1/app.ts"
		grep -q 'backup_every: "1m"' "$RD/tasks-x1/app.ts" || fail "the period was not declared in tasks-x1/app.ts"
	fi
	nx apply -f tasks-x1/tasks.ts --tenant root/home --plan
	[ "$CODE" = 0 ] || fail "apply --plan: $OUT"
	if has "~ volume tasks-files"; then
		need "backed up together with tasks-db, as one set" "the plan of backup_every 1m on tasks-files"
		# Found here, not a check: the plan says "runs at the set's period" only under a member it
		# writes, so a change to tasks-files alone says nothing under tasks-db, whose runs go
		# from every 1h to every 1m (plans/release-13.md, "Build log: X, the two halves on machines").
		if has "runs at the set's period"; then
			note "the plan: $(say "$OUT" | grep -m1 "runs at the set's period" | sed 's/^ *//' | cut -c1-160)"
		else
			note "the plan names tasks-files's set and its new period; it says nothing under tasks-db, which is not written, though its runs go from every 1h to every 1m"
		fi
		nx apply -f tasks-x1/tasks.ts --tenant root/home --wait
		[ "$CODE" = 0 ] || fail "apply --wait: $(say "$OUT" | tail -5)"
	else
		note "backup_every 1m on tasks-files is declared already"
	fi
	DB=$(vid tasks-db) FI=$(vid tasks-files)
	CA=$ADIR/volumes/$DB/data/x1-counter CB=$ADIR/volumes/$FI/data/x1-counter
	[ -d "${CA%/*}" ] && [ -d "${CB%/*}" ] || fail "the volumes' data folders are not at $ADIR/volumes/ID/data"
	# T2's writer (scripts/release-13.d/node.sh, Tn.2): a counter to the first volume, then the
	# second, each write synced, with no pause; each stall of over 0.3 s logged.
	cat >"$RD/writer.py" <<'EOF'
import os, sys, time
a, b, log = sys.argv[1:4]
fa = os.open(a, os.O_WRONLY | os.O_CREAT, 0o644)
fb = os.open(b, os.O_WRONLY | os.O_CREAT, 0o644)
out = open(log, "a", buffering=1)
n, last = 0, time.time()
out.write("start %.3f\n" % last)
while True:
    n += 1
    s = ("%d" % n).encode().ljust(24) + b"\n"
    os.pwrite(fa, s, 0)
    os.fsync(fa)
    os.pwrite(fb, s, 0)
    os.fsync(fb)
    now = time.time()
    if now - last > 0.3:
        out.write("stall %.3f %.3f %.3f %d\n" % (last, now, now - last, n))
    last = now
EOF
	systemctl stop nextgen-x1-writer >/dev/null 2>&1
	systemctl reset-failed nextgen-x1-writer >/dev/null 2>&1
	: >"$RD/writer.log"
	systemd-run -q --unit nextgen-x1-writer python3 -I "$RD/writer.py" "$CA" "$CB" "$RD/writer.log" || fail "starting the writer"
	sleep 2
	counter() { tr -d ' \n' <"$1" 2>/dev/null; }
	c0=$(counter "$CA")
	[ -n "$c0" ] && [ "$c0" -gt 0 ] || { systemctl stop nextgen-x1-writer; fail "the writer writes nothing"; }
	OLDSET=$(rec tasks-db newest_set)
	n0=$(counter "$CA")
	N0T=$(date +%s.%N)
	T0=$SECONDS
	# The run comes at the period, not on an order of the script's: a set whose stated time is
	# before n0 was read is passed over, and the next one is taken.
	while :; do
		waitset 200
		awk -v a="$(date -d "$SETAT" +%s.%N)" -v b="$N0T" 'BEGIN { exit !(a > b) }' && break
		note "set $SET was stated at $SETAT, before the writer's count was read: the next run is taken"
		OLDSET=$SET
	done
	n1=$(counter "$CA")
	systemctl stop nextgen-x1-writer
	note "the writer was at $n0 when the wait began and at $n1 when both records named set $SET ($((SECONDS - T0)) s)"
	line=$(jl | grep -F "backup run $SET of set $SET: " | grep -E 'frozen for|nothing was frozen' | tail -1)
	note "agent: ${line#*"backup run $SET of set $SET: "}" | cut -c1-200
	ws=$(awk '$1 == "stall" && $4 > m { m = $4 } END { printf "%.2f", m }' "$RD/writer.log")
	note "the writer's longest stall: $ws s"
	rm -rf "$RD/fetch"
	for v in $VOLS; do
		off fetch "$v" --id "$(rec "$v" newest)" --to "$RD/fetch/$v" >"$RD/fetch-$v.out" 2>&1 || fail "fetching $v's backup: $(tail -3 "$RD/fetch-$v.out")"
	done
	fa=$(find "$RD/fetch/tasks-db" -name x1-counter | head -1) fb=$(find "$RD/fetch/tasks-files" -name x1-counter | head -1)
	[ -n "$fa" ] && [ -n "$fb" ] || fail "a fetched backup holds no x1-counter"
	ca=$(counter "$fa") cb=$(counter "$fb")
	rm -rf "$RD/fetch"
	note "the two backups, fetched: tasks-db holds $ca (written first), tasks-files holds $cb (written second)"
	[ -n "$ca" ] && [ -n "$cb" ] && [ "$cb" -gt "$n0" ] && [ "$ca" -lt "$n1" ] || fail "the backups' counters $ca and $cb are not from during the run ($n0 to $n1)"
	[ "$cb" -gt "$ca" ] && fail "the second counter $cb is ahead of the first $ca by $((cb - ca)): the snapshots are not of one instant"
	[ "$ca" = "$cb" ] || [ "$ca" = "$((cb + 1))" ] || fail "the first counter $ca is ahead of the second $cb by $((ca - cb)), more than the writer's one step"
	pass "X X.w the writer of Tn.2 across the application's two volumes during a set's run, at backup_every 1m declared on tasks-files: in the two backups the first counter equals the second or is one ahead ($ca and $cb)"
	;;

5.1)
	step "5.1 after the reboot"
	end=$((SECONDS + 120))
	until "$BIN" status >/dev/null 2>&1; do [ $SECONDS -lt $end ] || fail "the server does not answer 120 s after the boot"; sleep 2; done
	T0=$SECONDS
	waitready 300 || fail "the application is not ready 300 s after the server answered: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	note "both workloads ready $((SECONDS - T0)) s after the server answered; instances tasks $(vf tasks instance.id | cut -c1-8)-$(vf tasks instance.generation), tasks-db $(vf tasks-db instance.id | cut -c1-8)-$(vf tasks-db instance.generation)"
	n=0
	for m in "$ADIR"/volumes/*; do
		mountpoint -q "$m" || continue
		timeout 10 sh -c "echo x1 >'$m/.x1-probe' && sync -f '$m/.x1-probe' && rm -f '$m/.x1-probe'" || fail "a write to the volume mounted at $m did not end in 10 s: it is frozen"
		n=$((n + 1))
	done
	[ "$n" -ge 2 ] || fail "$n volumes are mounted under $ADIR/volumes, want 2"
	jl_b=$(journalctl -b -u nextgen-agent.service -o cat --no-pager 2>/dev/null | grep -c "was frozen at the agent's start")
	note "a write to each of the $n volumes mounted ended at once; lines of a thaw at the agent's start this boot: $jl_b"
	OLDSET=$(rec tasks-db newest_set)
	T0=$SECONDS
	waitset 200
	attarget "$SET"
	note "the next backup: set $SET at $SETAT, $((SECONDS - T0)) s after the check, at the target tagged set=$SET"
	pass "X 5.1 the node rebooted: every instance is back, no volume is frozen, and the next backup is one set"
	;;

h)
	step "X.h with the application's workloads held, no run is ordered; lifted, the next run is one set"
	[ -d "$RD/tasks-x1" ] || fail "no tasks-x1: run step w first"
	# tasks-x1-held declares hold "recovering" on both workloads; tasks-x1-lift declares "none",
	# since a put that leaves hold out is refused while it is held (P0523).
	for h in held:recovering lift:none; do
		[ -d "$RD/tasks-x1-${h%%:*}" ] && continue
		cp -r "$RD/tasks-x1" "$RD/tasks-x1-${h%%:*}"
		sed -i "s|^    ready_within: \"60s\",\$|    ready_within: \"60s\",\\n    hold: \"${h#*:}\",|" "$RD/tasks-x1-${h%%:*}/app.ts"
		[ "$(grep -c "hold: \"${h#*:}\"" "$RD/tasks-x1-${h%%:*}/app.ts")" = 2 ] || fail "hold ${h#*:} was not declared on both workloads in tasks-x1-${h%%:*}/app.ts"
	done
	if [ "$(vf tasks hold)" != none ] || [ "$(vf tasks-db hold)" != none ]; then
		nx apply -f tasks-x1-lift/tasks.ts --tenant root/home --no-wait
		[ "$CODE" = 0 ] || fail "lifting a hold an earlier run left: $OUT"
		waitready 300 || fail "the application is not ready 300 s after an earlier run's hold was lifted"
		note "a hold an earlier run left was lifted first"
	fi
	DB=$(vid tasks-db) FI=$(vid tasks-files)
	nx apply -f tasks-x1-held/tasks.ts --tenant root/home --no-wait
	[ "$CODE" = 0 ] || fail "applying the hold: $OUT"
	HIDX=$(say "$OUT" | sed -n 's/.*committed at index \([0-9.]*\).*/\1/p' | tail -1)
	[ -n "$HIDX" ] || fail "no commit index in the hold's output: $OUT"
	end=$((SECONDS + 120))
	until [ "$(vf tasks hold)" = recovering ] && [ "$(vf tasks-db hold)" = recovering ] && [ "$(vf tasks ready)" != ready ] && [ "$(vf tasks-db ready)" != ready ]; do
		[ $SECONDS -lt $end ] || fail "the workloads are not held and stopped 120 s after the hold: tasks $(vf tasks hold) $(vf tasks ready), tasks-db $(vf tasks-db hold) $(vf tasks-db ready)"
		sleep 2
	done
	sleep 10
	ndb=$(tcount tasks-db) nfi=$(tcount tasks-files)
	[ -n "$ndb" ] && [ -n "$nfi" ] || fail "listing the target"
	odb=$(rec tasks-db newest) ofi=$(rec tasks-files newest)
	note "held at index $HIDX; the target lists $ndb backups of tasks-db and $nfi of tasks-files; waiting 150 s, over two periods of 1m"
	sleep 150
	for v in $DB $FI; do
		d=$("$BIN" decisions --from "$HIDX" --target "$v" 2>/dev/null </dev/null | grep -E ' orders (set )?run ')
		[ -z "$d" ] || fail "a run was ordered after the hold: $d"
	done
	mdb=$(tcount tasks-db) mfi=$(tcount tasks-files)
	[ "$mdb" = "$ndb" ] && [ "$mfi" = "$nfi" ] || fail "the target gained a backup under the hold: tasks-db $ndb to $mdb, tasks-files $nfi to $mfi"
	[ "$(rec tasks-db newest)" = "$odb" ] && [ "$(rec tasks-files newest)" = "$ofi" ] || fail "a record took a new backup under the hold"
	note "under the hold: no decision after index $HIDX orders a run of either volume; the target lists $mdb and $mfi, as before"
	OLDSET=$(rec tasks-db newest_set)
	nx apply -f tasks-x1-lift/tasks.ts --tenant root/home --no-wait
	[ "$CODE" = 0 ] || fail "lifting the hold: $OUT"
	T0=$SECONDS
	waitset 200
	attarget "$SET"
	note "lifted: the next backup is set $SET at $SETAT, $((SECONDS - T0)) s after the lift, at the target tagged set=$SET"
	waitready 300 || fail "the application is not ready 300 s after the lift: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	pass "X X.h with the application's workloads held no run is ordered and nothing new is at the target; lifted, the next run is one set"
	;;

*) fail "no phase $STEP" ;;
esac
exit 0
