#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2029,SC2034,SC2154 # A && B || fail on purpose; quoted for the machine; variables read by eval
# release-13.d/machines.sh: group X of plans/release-13.md, the early part of slice X: the two
# halves of a backup set together on real machines. The control plane orders the set (slice T1)
# and the agent freezes, snapshots and thaws it (slice T2), on a node installed by the pages,
# with the application of docs/an-application.md and its backup target on a second machine.
# Runnable alone, or as group X of scripts/release-13.sh:
#
#   bash scripts/release-13.d/machines.sh             every step, in order
#   bash scripts/release-13.d/machines.sh w h         some of them: 1.1 1.2 t w 5.1 h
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
#        both backups carry that time and the tag set=SET. Its other half, backup list printing
#        one line for the set, waits for slice L and is printed as a WAIT line
#   X.t  the real control plane ordered the newest set and the real agent froze it: the agent's
#        journal prints the milliseconds frozen for that run, both backups at the target carry
#        one time and one set= tag, and one decision of controller:backups reads "orders set run"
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
# The plan's 2.x (backup now), 3.x (restore of a set) and 4.x (a removed call on the machine)
# wait for slices N and L and a later builder; their places are marked below.
#
# What it relies on from nextgen: `install`, `install --data`, `secret generate`, `apply -f FILE
# --plan|--wait`, `backup target set`, `get volume_backup NAME --field newest_set|newest_at|newest`,
# `get volume NAME --field id`, `view volume`, `view workload NAME --field ready|hold`,
# `decisions --from INDEX --target ID` and its reason "orders set run SHORT on node N, of volumes
# ...", the offline `backup list --repo PATH/NAME=URL` and `backup fetch --repo ... --id ID --to D`
# (each with --credential, --secret-key, --cacert), the repository name ADDRESS/root.home.NAME,
# the agent's dir /var/lib/nextgen/agent/volumes/ID/data, and the agent's line "backup run R of
# set S: N volumes frozen for M ms".
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-x1
STEPS_ALL="1.1 1.2 t w 5.1 h"
LINES="1.1 1.2 X.t X.w 5.1 X.h 6.1"
# The plan's lines this group does not show yet, each with what it waits for.
# 2.1 to 2.3 (backup now): slice N.  3.1, 3.2 (a restore of a set): slice L.
# 4.1 to 4.3 (a removed call on the machine): a later builder.  5.2 (the cost): slice M.

# ---- the laptop's half ----
if [ "${X_INSIDE:-0}" != 1 ]; then
	WANT=""
	for a in "$@"; do
		case $a in
		X) WANT="$STEPS_ALL" ;;
		1.1 | 1.2 | t | w | 5.1 | h) WANT="$WANT $a" ;;
		*) say "usage: bash scripts/release-13.d/machines.sh [1.1|1.2|t|w|5.1|h]..." >&2; exit 2 ;;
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
rec() { "$BIN" get volume_backup "$1" --tenant home --field "$2" 2>/dev/null </dev/null | unq; } # rec VOLUME FIELD
vid() { "$BIN" get volume "$1" --tenant home --field id 2>/dev/null </dev/null | unq; }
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
	say "WAIT X 1.2 and backup list prints one line for it: waits for slice L; backup list today prints:"
	"$BIN" backup list --tenant root/home 2>&1 </dev/null | sed 's/^/     /' | cut -c1-160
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
