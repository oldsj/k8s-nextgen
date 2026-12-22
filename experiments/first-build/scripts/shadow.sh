#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2029,SC2034,SC2046 # expect's words split on purpose; A && B || C on purpose; quoted for the node; read by eval
# shadow.sh: the home in shadow (plans/home-in-shadow.d/shadow0.md). One public service at a time
# is run from its real image on a test node installed by the pages, in the Sandbox class, in a
# tenant of its own, with generated data and generated secrets, and gets one row: runs; runs with
# a named change; or fails, with the step, the diagnosis and the instance's last lines. The script
# names no service: each service is a folder kept outside the repository.
#
#   bash scripts/shadow.sh setup              once: install, install --data, a backup target
#   bash scripts/shadow.sh DIR...             a row for each service folder, appended to the rows
#   bash scripts/shadow.sh table              the rows as a markdown table, the last row of each folder
#   bash scripts/shadow.sh together DIR...    every folder up at once, and the whole node measured
#   bash scripts/shadow.sh together --fill DIR...
#                                             the folders added one at a time until the room runs out
#   bash scripts/shadow.sh together-down DIR...
#                                             their tenants emptied, as a service run's clean-up does
#
# From the environment, none of them printed:
#   SHADOW_NODE_SSH    the node: a fresh Ubuntu 24.04 amd64 machine with an empty second disk;
#                      root through sudo -n. 4 GiB and 2 CPUs ran three services one after another.
#   SHADOW_TARGET_SSH  the machine for the backup target (setup only): a second machine, or the node
#                      itself (the same alias, or an alias with the same HostName), which then holds
#                      its own target on its loopback; only a test node may keep its backups on itself
#   SHADOW_SSH_CONFIG  optional: the ssh configuration file both are read from
#   SHADOW_DISK        optional: the node's empty disk for install --data (default /dev/sdb)
#   SHADOW_TARGET_NAME optional: how the node reaches the target (default: its alias's HostName)
#   SHADOW_BUNDLE      optional: a bundle built already (scripts/first/bundle.sh)
#   SHADOW_ROWS        the rows file, outside the repository or in a path git ignores; needed
#                      by a service run and by table. The rows name services: keep them private.
#   SHADOW_TOGETHER    the file of together's summaries, one line each, kept like SHADOW_ROWS;
#                      needed by together. The summaries name services too.
#   SHADOW_IDLE        optional: seconds idle before memory is read (default 60)
#   SHADOW_FLOOR       optional: together --fill stops below this many MiB available (default 300)
#   SHADOW_SETTLE      optional: seconds after a start before --fill reads the room (default 30)
# Without SHADOW_NODE_SSH it prints SKIP for each step, naming the variables, and exits 0; setup
# needs SHADOW_TARGET_SSH too. It refuses a node marked live (/etc/nextgen/live). It never makes,
# starts, stops or deletes a machine.
#
# setup with SHADOW_TARGET_SSH naming the node: restic's rest-server, pinned by SHA-256, on the
# node's loopback with TLS and a generated password, its data on the system disk outside the
# volume group, as a systemd unit; then the secret backup-target and the backup_target default
# with the fields `backup target set` writes, declared by a changeset as scripts/restore-room.sh
# declares its own, since `backup target set` refuses a target on the cluster's own machine,
# rightly for a real install. The store's own backup settings (backup.env) are not written, so
# `backup now --store` has no target there; a volume's backups do.
#
# A service folder holds service.ts, the declaration, which may import files beside it, and
# expect, which the harness reads; nothing secret. expect is one setting a line, "#" a comment:
#   kind KIND...                  how the row names the service ("a notification server")
#   blocked X...                  not run: the row says "blocked: needs X..." (shared files, a GPU,
#                                 a VPN exit, a second network, UDP, a device)
#   secret NAME FIELD             generated on the node before the apply (repeatable)
#   answer WORKLOAD PORT PATH STATUS [TEXT...]
#                                 (b): a GET from the node to the instance's address, straight,
#                                 must give STATUS, and TEXT in the body when given
#   route HOST PATH STATUS        (b) also through the cluster's gateway, with the cluster's root
#   marker none                   no data: (c) and (d) are skipped, the row says "no data"
#   marker file VOLUME            a file .shadow-marker in the volume's data folder on the node
#   marker sql WORKLOAD USER DB SECRET FIELD
#                                 a row in table shadow_marker, by psql from the node to the
#                                 instance, with the password read from the secret into a file
#   marker http WORKLOAD PORT PUTPATH GETPATH
#                                 the marker sent by PUT, then found in the body of a GET
#   restart WORKLOAD              (c): the workload restarted by one harmless change, an
#                                 environment variable SHADOW_RESTART added by override()
#   volume VOLUME                 (d): the volume backed up now and restored; its backup set's
#                                 other volumes come back with it (default: marker file's volume)
#   ref WORKLOAD TEXT...          how the image reference was chosen (an index's digest, a
#                                 platform manifest's digest for a Docker manifest list, a tag)
#   change TEXT...                one named change the declaration makes against the image's
#                                 defaults (repeatable): a writable path, a listen address, a
#                                 user, a config value
#   ready SECONDS                 how long apply --wait may take (default 300)
#
# For each service, in tenant root/sh-NAME (NAME the folder's name), the steps and their verdicts:
#   (a) starts      apply --wait exits 0 and every workload of the tenant is ready
#   (b) answers     the request of answer (and route) gets its status and text, within 60 s
#   (c) restart     a marker written, the workload restarted by a change of one setting, a new
#                   generation ready, the marker read back the same
#   (d) restore     backup now of the volume; the marker changed; volume restore of the volume's
#                   set to that backup; every workload ready; the first marker read back
#   (e) memory      after SHADOW_IDLE s idle, each workload's cgroup memory.current, in MiB, and
#                   what it declared
# A step that fails writes the row with the diagnosis and the instance's last lines and the
# service's later steps are not run. Pass or fail, the tenant is then emptied: its routes,
# workloads and volumes deleted. Once the store holds none of its volumes as live or being
# deleted, so that their node has set each aside, the copies set aside for the tenant's volumes,
# by those deletes and by (d)'s restore, are removed by `nextgen volume aside remove`, naming
# only a copy whose identity the store holds as a volume of this tenant. Then `volume aside list`
# must name no copy of the tenant, and every other copy on the node must still be there. The
# volumes' data is then gone from the node (it is a test node), so the next service starts clean;
# the backups (d) took stay on the backup target, which nothing here prunes. The tenant and its
# secrets stay, since this stage deletes neither. A service with no marker skips (c) and (d). The
# script exits 0 when every row is not a fail and every clean-up held.
#
# together DIR...: each folder applied in its own tenant root/sh-NAME, its secrets generated, one
# after another, and for each (a) and (b) once. A service that does not start is recorded, its
# tenant emptied, and the rest go on; one that starts and does not answer is recorded and stays.
# Then after SHADOW_IDLE s at rest, and over one more minute, the whole: the node's memory used
# and available (free -m; MemAvailable), the sandboxes' cgroup memory in all, the control plane's,
# the agent's and the gateway's (their units' cgroups), each with its anon part, since
# memory.current counts the page cache a cgroup caused, such as the image layers the agent
# unpacks; the RSS of the runsc processes, one for each sandbox, which sit in the agent's unit and
# not in the sandboxes' cgroups; each workload's memory; the load average; the CPU busy over the
# minute (the node's from /proc/stat, the units' and the sandboxes' from their cpu.stat); and the
# volume group's room used. One summary is printed and appended as one line to SHADOW_TOGETHER.
# The services stay up until together-down DIR... empties their tenants. It exits 0 when every
# service started and answered.
# together --fill DIR...: the folders added one at a time in the order given; SHADOW_SETTLE s
# after each starts, the node's MemAvailable is read. It stops at the first service that leaves
# less than SHADOW_FLOOR MiB available, which is taken down again, or at the first that fails to
# start for room (R0106, R0108, or the node's "no room to make it"), and prints how many were
# held: as many as one machine holds. One that fails for another reason is recorded and the rest
# go on. The whole is then measured as above and appended; it fails when the node holds the
# services it counted with less than SHADOW_FLOOR MiB available.
set -u
set -f # a path in expect is a word, never a pattern

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-shadow
COLS="when	service	kind	verdict	starts	answers	restart	restore	memory	image	changes	diagnoses	seconds	note"

# ---- the laptop's half ----
if [ "${SHADOW_INSIDE:-0}" != 1 ]; then
	MODE=rows
	case "${1:-}" in
	"") MODE=none ;;
	setup | table) MODE=$1 ;;
	together)
		MODE=together
		shift
		[ "${1:-}" = --fill ] && { MODE=fill && shift; }
		;;
	together-down) MODE=down && shift ;;
	esac
	case $MODE in
	rows | table) [ -n "${SHADOW_ROWS:-}" ] || { [ -z "${SHADOW_NODE_SSH:-}" ] && [ "$MODE" != table ]; } || { say "set SHADOW_ROWS to the rows file: the rows name services, so keep it outside the repository" >&2; exit 2; } ;;
	together | fill) [ -n "${SHADOW_TOGETHER:-}" ] || [ -z "${SHADOW_NODE_SSH:-}" ] || { say "set SHADOW_TOGETHER to the summaries file: the summaries name services, so keep it outside the repository" >&2; exit 2; } ;;
	esac
	if [ "$MODE" = table ]; then
		[ -s "$SHADOW_ROWS" ] || { say "no rows yet" >&2; exit 1; }
		# The header, then the last row of each service folder, in the order of those rows: a
		# folder run again has its earlier rows left out.
		awk -F'\t' 'NR == FNR { if (FNR > 1) last[$2] = FNR; next }
			FNR == 1 || last[$2] == FNR { gsub(/\|/, "\\|"); s = "|"; for (i = 1; i <= NF; i++) s = s " " $i " |"; print s
				if (FNR == 1) { s = "|"; for (i = 1; i <= NF; i++) s = s "---|"; print s } }' "$SHADOW_ROWS" "$SHADOW_ROWS"
		exit 0
	fi
	if [ -z "${SHADOW_NODE_SSH:-}" ] || { [ "$MODE" = setup ] && [ -z "${SHADOW_TARGET_SSH:-}" ]; }; then
		why="SHADOW_NODE_SSH (and for setup SHADOW_TARGET_SSH) are not set: no node installed by the pages and no machine for the backup target"
		case $MODE in
		none) for a in setup DIR together together-down; do say "SKIP shadow $a: $why"; done ;;
		together | fill | down) for a in "$@"; do say "SKIP shadow together $(basename "$a"): $why"; done ;;
		*) for a in "$@"; do say "SKIP shadow $(basename "$a"): $why"; done ;;
		esac
		exit 0
	fi
	[ "$MODE" != none ] && { [ $# -gt 0 ] || [ "$MODE" = setup ]; } || { say "usage: bash scripts/shadow.sh setup | DIR... | table | together [--fill] DIR... | together-down DIR..." >&2; exit 2; }
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${SHADOW_SSH_CONFIG:-}" ] && SSHO=(-F "$SHADOW_SSH_CONFIG" "${SSHO[@]}")
	sn() { ssh "${SSHO[@]}" "$SHADOW_NODE_SSH" "$@"; }
	lfail() { say "FAIL shadow $1: $2" >&2; [ -n "${W:-}" ] && rm -rf "$W"; exit 1; }
	case $(sn uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	*) lfail setup "the node named by SHADOW_NODE_SSH does not answer, or is not amd64" ;;
	esac
	W=$(mktemp -d "${TMPDIR:-/tmp}/shadow.XXXXXX")
	sn "sudo -n mkdir -p $RD/svc && sudo -n chown \$(id -u) $RD $RD/svc" && sn "cat >$RD/shadow.sh" <"$0" || lfail setup "copying the script to the node"
	inside() { sn "sudo -n env SHADOW_INSIDE=1 SHADOW_PHASE='$1' SHADOW_ARG='${2:-}' SHADOW_DISK=${SHADOW_DISK:-/dev/sdb} SHADOW_IDLE=${SHADOW_IDLE:-60} SHADOW_SETTLE=${SHADOW_SETTLE:-30} bash $RD/shadow.sh"; }
	if [ "$MODE" = setup ]; then
		if [ -n "${SHADOW_BUNDLE:-}" ]; then
			BUNDLE=$SHADOW_BUNDLE
		else
			BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --arch "$ARCH" --out "$W" 2>"$W/bundle.err" | tail -1)
		fi
		[ -f "$BUNDLE" ] || lfail setup "no bundle: $(tail -3 "$W/bundle.err" 2>/dev/null)"
		sn "rm -rf $RD/nextgen $RD/b.tar.gz && cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" || lfail setup "copying the bundle"
		inside setup || lfail setup "the node's setup failed, above"
		hostof() { ssh "${SSHO[@]}" -G "$1" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }'; }
		if ! sn "sudo -n nextgen get backup_target default --tenant root" >/dev/null 2>&1; then
			if [ "$SHADOW_TARGET_SSH" = "$SHADOW_NODE_SSH" ] || [ "$(hostof "$SHADOW_TARGET_SSH")" = "$(hostof "$SHADOW_NODE_SSH")" ]; then
				inside selftarget || lfail setup "the node as its own backup target, above"
			else
				TNAME=${SHADOW_TARGET_NAME:-$(hostof "$SHADOW_TARGET_SSH")}
				[ -n "$TNAME" ] || lfail setup "no name for the target: set SHADOW_TARGET_NAME"
				BAK_TARGET_SSH=$SHADOW_TARGET_SSH BAK_SSH_CONFIG=${SHADOW_SSH_CONFIG:-} bash "$ROOT/scripts/home-trial/backup-target.sh" target up --dir "$W/target" --name "$TNAME" --yes >"$W/target-up.out" 2>&1 ||
					lfail setup "backup-target.sh target up: $(tail -3 "$W/target-up.out")"
				TPORT=$(sed -n 's/^PORT=//p' "$W/target/target.env")
				{ sn "mkdir -p $RD/target && cat >$RD/target/credential && chmod 600 $RD/target/credential" <"$W/target/credential" &&
					sn "cat >$RD/target/ca.pem" <"$W/target/ca.pem" &&
					printf 'https://%s:%s/cluster\n' "$TNAME" "$TPORT" | sn "cat >$RD/target/address"; } || lfail setup "copying the target's credential and authority to the node"
				inside target || lfail setup "backup target set, above"
			fi
		else
			say "   a backup target is declared already: kept"
		fi
		say "PASS shadow setup: the node is installed by the pages, with a place for volumes and a backup target"
		rm -rf "$W"
		exit 0
	fi
	# folder DIR: the service folder's name checked, and the folder copied to the node.
	folder() {
		local d=${1%/} name
		name=$(basename "$d")
		case $name in *[!a-z0-9-]* | "") lfail "$name" "a service folder's name is lowercase letters, digits and hyphens" ;; esac
		[ "$MODE" = down ] && return 0
		[ -f "$d/expect" ] || lfail "$name" "no expect file in the folder"
		grep -q '^blocked ' "$d/expect" || [ -f "$d/service.ts" ] || lfail "$name" "no service.ts in the folder"
		sn "rm -rf $RD/svc/$name && mkdir -p $RD/svc/$name" && COPYFILE_DISABLE=1 tar -C "$d" -cf - --exclude '._*' . | sn "tar -C $RD/svc/$name --warning=no-unknown-keyword -xf -" || lfail "$name" "copying the folder to the node"
	}

	if [ "$MODE" = together ] || [ "$MODE" = fill ] || [ "$MODE" = down ]; then
		names=()
		for d in "$@"; do
			folder "$d"
			[ "$MODE" != down ] && grep -q '^blocked ' "${d%/}/expect" && lfail "$(basename "${d%/}")" "a blocked folder is not run together"
			names+=("$(basename "${d%/}")")
		done
		if [ "$MODE" = down ]; then
			bad=0
			for name in "${names[@]}"; do
				say "== $name"
				inside down "$name" || bad=$((bad + 1))
			done
			rm -rf "$W"
			say "shadow together-down: ${#names[@]} tenants emptied, $bad clean-ups that did not hold"
			[ "$bad" = 0 ]
			exit
		fi
		FLOOR=${SHADOW_FLOOR:-300}
		case $FLOOR in "" | *[!0-9]*) lfail together "SHADOW_FLOOR is a whole number of MiB" ;; esac
		held=() out="" answers="" why=""
		for name in "${names[@]}"; do
			say ""
			say "== $name"
			inside up "$name" | tee "$W/$name.up"
			u=$(sed -n 's/^UP	//p' "$W/$name.up" | tail -1)
			[ -n "$u" ] || u="$name	fails: the node's half printed no line	-	-	no	-	$(grep -v '^UP' "$W/$name.up" | tail -2 | tr '\t\n' '  ' | cut -c1-200)"
			verdict=$(say "$u" | cut -f2)
			case $verdict in
			starts*) ;;
			*)
				out="${out:+$out; }$name: $verdict"
				if [ "$MODE" = fill ] && [ "$(say "$u" | cut -f5)" = yes ]; then
					why="$name failed to start for room"
					break
				fi
				continue
				;;
			esac
			answers="${answers:+$answers; }$name $(say "$u" | cut -f4 | cut -c1-120)"
			if [ "$MODE" = fill ]; then
				av=$(inside avail | sed -n 's/^AVAIL	//p' | tail -1)
				say "   $name started; ${SHADOW_SETTLE:-30} s later the node has ${av:-an unread number of} MiB available (the floor: $FLOOR MiB)"
				# The room check: the service that leaves less than the floor is not held.
				case $av in "" | *[!0-9]*) av=-1 ;; esac
				if [ "$av" -lt "$FLOOR" ]; then
					why="$name left the node $av MiB available, below the floor of $FLOOR MiB, and was taken down again"
					out="${out:+$out; }$name: left $av MiB available, below the floor"
					inside down "$name" >"$W/$name.down" 2>&1 || say "   the clean-up of $name did not hold: $(tail -2 "$W/$name.down" | tr '\n' ' ')"
					break
				fi
			fi
			held+=("$name")
		done
		say ""
		say "== the whole: ${#held[@]} services up; ${SHADOW_IDLE:-60} s at rest, then one minute measured"
		inside measure "${held[*]}" | tee "$W/measure.out"
		m=$(sed -n 's/^MEASURE	//p' "$W/measure.out" | tail -1)
		[ -n "$m" ] || lfail together "the node's measure printed no line"
		avail=$(say "$m" | cut -f3)
		[ -s "$SHADOW_TOGETHER" ] || { mkdir -p "$(dirname "$SHADOW_TOGETHER")" && say "when	mode	given	held	not held	MiB total	MiB used	MiB available	sandboxes MiB	server MiB	agent MiB	gateway MiB	each workload	load 1 5 15	node CPU busy % of all CPUs	server % of one core	agent % of one core	gateway % of one core	sandboxes % of one core	volume group used MiB	volume group MiB	anon MiB server agent gateway sandboxes	runsc outside the sandboxes RSS MiB	idle s	answers	note" >"$SHADOW_TOGETHER"; } || lfail together "cannot write the summaries file"
		rc=0
		if [ "$MODE" = fill ]; then
			[ -n "$why" ] || why="every folder given was added, and the node stayed at or above the floor"
			note="as many as one machine holds: ${#held[@]}; it stopped because $why"
			say "as many as one machine holds: ${#held[@]} of the ${#names[@]} folders given (${held[*]:-none}), with $avail MiB available at rest and a floor of $FLOOR MiB; it stopped because $why"
			if [ "$avail" -lt "$FLOOR" ]; then
				say "FAIL shadow together --fill: the node holds the ${#held[@]} services it counted with $avail MiB available, below the floor of $FLOOR MiB"
				note="$note; FAIL: $avail MiB available with them, below the floor"
				rc=1
			fi
		else
			note="${#held[@]} of ${#names[@]} started"
			[ -z "$out" ] || rc=1
			case "; $answers" in *"; "*" no ("*) rc=1 ;; esac
		fi
		say "$(date -u +%FT%TZ)	$MODE	${names[*]}	${held[*]:--}	${out:--}	$m	${SHADOW_IDLE:-60}	${answers:--}	$note" >>"$SHADOW_TOGETHER"
		rm -rf "$W"
		say ""
		say "shadow together: ${#held[@]} of ${#names[@]} held${out:+ (not held: $out)}; one summary appended; they stay up until: bash scripts/shadow.sh together-down DIR..."
		exit $rc
	fi

	[ -s "$SHADOW_ROWS" ] || { mkdir -p "$(dirname "$SHADOW_ROWS")" && say "$COLS" >"$SHADOW_ROWS"; } || lfail rows "cannot write the rows file"
	n=0 bad=0 unclean=0
	for d in "$@"; do
		d=${d%/}
		name=$(basename "$d")
		folder "$d"
		say ""
		say "== $name"
		inside svc "$name" | tee "$W/$name.out"
		[ "${PIPESTATUS[0]}" = 3 ] && unclean=$((unclean + 1))
		row=$(sed -n 's/^ROW	//p' "$W/$name.out" | tail -1)
		[ -n "$row" ] || row="$(date -u +%FT%TZ)	$name	-	fails: the node's half printed no row	-	-	-	-	-	-	-	-	-	$(grep -v '^ROW' "$W/$name.out" | tail -2 | tr '\t\n' '  ' | cut -c1-300)"
		say "$row" >>"$SHADOW_ROWS"
		n=$((n + 1))
		case $(say "$row" | cut -f4) in fails*) bad=$((bad + 1)) ;; esac
	done
	rm -rf "$W"
	say ""
	tail=""
	[ "$unclean" = 0 ] || tail=", and $unclean clean-ups that did not hold"
	say "shadow: $n rows written, $bad of them fails$tail"
	[ "$bad" = 0 ] && [ "$unclean" = 0 ]
	exit
fi

# ---- on the node, as root, one phase ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
cd "$RD" || exit 1
B=$RD/nextgen ADIR=/var/lib/nextgen/agent BIN=/usr/local/bin/nextgen
nx() { OUT=$("$BIN" "$@" 2>&1 </dev/null); CODE=$?; }
unq() { sed 's/^"\(.*\)"$/\1/'; }
one() { tr '\t\n' '  ' | sed 's/  */ /g' | cut -c1-"${1:-300}"; }

case ${SHADOW_PHASE:-} in
setup)
	[ -x "$B/install" ] || { say "FAIL: no unpacked bundle in $B" >&2; exit 1; }
	if [ ! -f /etc/nextgen/agent.env ]; then
		"$B/install" >"$RD/install.out" 2>&1 || { say "FAIL install: $(tail -5 "$RD/install.out")" >&2; exit 1; }
		say "   $(grep -m1 '^install: done' "$RD/install.out" | cut -c1-120)"
		"$B/install" --data "$SHADOW_DISK" >"$RD/install-data.out" 2>&1 || { say "FAIL install --data: $(tail -5 "$RD/install-data.out")" >&2; exit 1; }
		say "   $(grep -m1 'data:' "$RD/install-data.out" | sed 's/^ *//' | cut -c1-140)"
	else
		say "   installed already: kept"
	fi
	# psql reads and writes the sql marker from the node; nothing else is added.
	command -v psql >/dev/null || { DEBIAN_FRONTEND=noninteractive apt-get install -y -q postgresql-client >"$RD/apt.out" 2>&1 || { apt-get update -q >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y -q postgresql-client >"$RD/apt.out" 2>&1; }; } ||
		{ say "FAIL: installing postgresql-client: $(tail -3 "$RD/apt.out")" >&2; exit 1; }
	say "   release $(sed -n 's/^release //p' "$B/RELEASE"), commit $(sed -n 's/^commit //p' "$B/RELEASE" | cut -c1-12); $(psql --version)"
	exit 0
	;;
target)
	nx backup target set --address "$(cat "$RD/target/address")" --credential "$RD/target/credential" --ca "$RD/target/ca.pem"
	[ "$CODE" = 0 ] || { say "FAIL backup target set: $OUT" >&2; exit 1; }
	say "   $(say "$OUT" | tail -1 | cut -c1-160)"
	exit 0
	;;
selftarget)
	# The node its own backup target, on its loopback, as scripts/restore-room.sh makes its own; the
	# header says why it is declared by a changeset. Remade whole while no target is declared.
	if "$BIN" get backup_target default --tenant root >/dev/null 2>&1 </dev/null; then
		say "   a backup target is declared already: kept"
		exit 0
	fi
	RS_VER=0.15.0 RS_SHA=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007 RS_PORT=18444 TD=/var/tmp/shadow-target U=shadow
	tfail() { say "FAIL the node as its own backup target: $*" >&2; exit 1; }
	systemctl disable -q --now shadow-target 2>/dev/null
	rm -rf $TD && mkdir -m 700 $TD && mkdir -m 700 $TD/data || tfail "making $TD"
	curl -fsSL -o $TD/rs.tgz "https://github.com/restic/rest-server/releases/download/v$RS_VER/rest-server_${RS_VER}_linux_amd64.tar.gz" || tfail "downloading rest-server"
	[ "$(sha256sum $TD/rs.tgz | cut -d' ' -f1)" = "$RS_SHA" ] || tfail "rest-server's tarball does not have the pinned SHA-256"
	tar -xzf $TD/rs.tgz -C $TD && install -m 755 "$TD/rest-server_${RS_VER}_linux_amd64/rest-server" $TD/rest-server && rm -rf $TD/rs.tgz "$TD/rest-server_${RS_VER}_linux_amd64" || tfail "unpacking rest-server"
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj /CN=shadow-target -addext subjectAltName=IP:127.0.0.1 -keyout $TD/rs.key -out $TD/rs.crt >/dev/null 2>&1 || tfail "the target's certificate"
	P=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
	printf '%s:{SHA}%s\n' $U "$(printf %s "$P" | openssl dgst -binary -sha1 | base64)" >$TD/htpasswd
	printf '[Unit]\nDescription=the shadow harness'"'"'s backup target, on this test node'"'"'s loopback\n[Service]\nExecStart=%s/rest-server --listen 127.0.0.1:%s --path %s/data --append-only --private-repos --htpasswd-file %s/htpasswd --tls --tls-cert %s/rs.crt --tls-key %s/rs.key\nRestart=on-failure\n[Install]\nWantedBy=multi-user.target\n' \
		$TD $RS_PORT $TD $TD $TD $TD >/etc/systemd/system/shadow-target.service
	systemctl daemon-reload && systemctl enable -q --now shadow-target || tfail "starting the target"
	(umask 077 && printf %s $U >$TD/u && printf %s "$P" >$TD/p)
	nx secret set backup-target "username=@$TD/u" "password=@$TD/p" --tenant root
	rm -f $TD/u $TD/p
	[ "$CODE" = 0 ] || tfail "secret set backup-target: $OUT"
	python3 -I -c 'import json, sys; print(json.dumps({"changes": [{"op": "put", "kind": "backup_target", "name": "default", "fields": {"protocol": "restic-rest", "address": sys.argv[1], "credential": "backup-target", "ca": open(sys.argv[2]).read()}}]}))' \
		"https://127.0.0.1:$RS_PORT/$U" $TD/rs.crt >$TD/target.json
	nx apply -f $TD/target.json --tenant root
	[ "$CODE" = 0 ] || tfail "applying the backup target: $OUT"
	say "   the node is its own backup target, on its loopback: rest-server $RS_VER (its SHA-256 pinned), append-only, TLS, a generated password, as the unit shadow-target; $(say "$OUT" | grep -m1 'committed at index')"
	exit 0
	;;
svc | up | down | measure | avail) ;;
*)
	say "FAIL: unknown phase ${SHADOW_PHASE:-}" >&2
	exit 1
	;;
esac

PHASE=$SHADOW_PHASE
# svcvars NAME: the service's folder on the node, its expect file and its tenant.
svcvars() { NAME=$1 S=$RD/svc/$1 TN=sh-$1 T=root/sh-$1 EX=$RD/svc/$1/expect; }
svcvars "${SHADOW_ARG%% *}"
ex() { sed 's/#.*//' "$EX" | awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print }'; } # every value of key k
ex1() { ex "$1" | head -1; }
KIND=$([ -f "$EX" ] && ex1 kind)
# The row's fields: each step's verdict, its seconds, and what was seen.
A="-" BV="-" C="-" D="-" E="-" DIAG="" SECS="" NOTE="" IMG="" VERDICT=""
CHANGES=$([ -f "$EX" ] && ex change | paste -sd ';' - | sed 's/;/; /g')
tick() { T0=$SECONDS; }
took() { SECS="$SECS$1 $((SECONDS - T0))s "; }
row() {
	local v=$VERDICT
	if [ -z "$v" ]; then
		if [ -n "$CHANGES" ]; then v="runs with a named change"; else v=runs; fi
	fi
	printf 'ROW\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$NAME" "${KIND:--}" "$v" "$A" "$BV" "$C" "$D" "$E" \
		"${IMG:--}" "${CHANGES:--}" "${DIAG:-none}" "${SECS% }" "$(say "${NOTE:--}" | one 600)"
}
workloads() { "$BIN" list workload --tenant "$T" 2>/dev/null </dev/null | awk '$NF == "live" { print $1 }'; }
vf() { "$BIN" view workload "$1" --tenant "$T" --field "$2" 2>/dev/null </dev/null; }
vid() { "$BIN" get volume "$1" --tenant "$T" --field id 2>/dev/null </dev/null | unq; }
# seen: every diagnosis open on the tenant's workloads now, added to DIAG once each.
seen() {
	local w c l
	for w in $(workloads); do
		c=$(vf "$w" diagnosis.code)
		[ -n "$c" ] || continue
		case " $DIAG " in *" $w:$c "*) continue ;; esac
		DIAG="${DIAG:+$DIAG }$w:$c"
		l=$(vf "$w" diagnosis.line | one 200)
		NOTE="${NOTE:+$NOTE; }$w $c: $l"
	done
}
# lastlines: each workload's last lines of output, into NOTE.
lastlines() {
	local w
	for w in $(workloads); do
		NOTE="${NOTE:+$NOTE; }$w last lines: $("$BIN" logs workload "$w" --tenant "$T" --tail 4 2>&1 </dev/null | one 240)"
	done
}
# cleanup: everything in the tenant this stage can delete: its routes, workloads and volumes, then
# the copies set aside for its volumes (aside), so the volumes' data goes with them (a test node).
# The tenant and its secrets stay: delete refuses a tenant in this stage (P0504) and no command
# deletes a secret, so a later run of the same folder finds the tenant empty and generates new
# versions of its secrets. It returns 1 when the tenant is not emptied or aside does not hold.
left() { local k; for k in route workload volume; do "$BIN" list "$k" --tenant "$T" 2>/dev/null </dev/null | awk '$NF == "live" { print $1 }'; done; }
cleanup() {
	local k o end
	"$BIN" get tenant "$TN" --tenant root >/dev/null 2>&1 </dev/null || return 0
	end=$((SECONDS + 180))
	while [ -n "$(left)" ]; do
		for k in route workload volume; do
			for o in $("$BIN" list "$k" --tenant "$T" 2>/dev/null </dev/null | awk '$NF == "live" { print $1 }'); do
				"$BIN" delete "$k" "$o" --tenant "$T" >>"$S/cleanup.out" 2>&1 </dev/null
			done
		done
		[ $SECONDS -lt $end ] || { say "   the tenant $T still holds $(left | paste -sd' ' -) 180 s after the deletes: $(tail -2 "$S/cleanup.out" | one 200)"; return 1; }
		sleep 5
	done
	# A deleted volume is listed as retiring until its node has set it aside, then as retired.
	end=$((SECONDS + 180))
	while [ -n "$("$BIN" list volume --tenant "$T" 2>/dev/null </dev/null | awk '$NF != "retired"')" ]; do
		[ $SECONDS -lt $end ] || { say "   the tenant $T still holds a volume being deleted 180 s after the deletes: $("$BIN" list volume --tenant "$T" 2>&1 </dev/null | awk '$NF != "retired"' | one 200)"; return 1; }
		sleep 3
	done
	say "   the tenant $T emptied: its routes, workloads and volumes deleted (the tenant and its secrets stay: this stage deletes neither)"
	aside
}
# aside: the copies set aside on this node for the tenant's volumes, by a delete or by (d)'s
# restore, removed by `nextgen volume aside remove`, naming only a copy whose identity the store
# holds as a volume of this tenant. Then volume aside list must name no copy of the tenant, and
# every copy it named before as another's, or as no tenant's, must still be there: a check read
# from the list's words, apart from the filter it checks.
aside() {
	local vg lv mine="" others="" keep o
	vg=$(sed -n 's/^NEXTGEN_VOLUME_GROUP=//p' /etc/nextgen/agent.env 2>/dev/null | tail -1 | tr -d '"')
	[ -n "$vg" ] || return 0 # no place for volumes, so nothing set aside
	nx volume aside list
	[ "$CODE" = 0 ] || { say "   volume aside list exited $CODE: $(say "$OUT" | one 200)"; return 1; }
	keep=$(say "$OUT" | grep "^  $vg/ngv-aside-" | grep -vF " of tenant $T (" | sed "s|^  $vg/\([^:]*\):.*|\1|")
	for lv in $(lvs --noheadings -o lv_name "$vg" 2>/dev/null | awk '$1 ~ /^ngv-aside-/ { print $1 }'); do
		if "$BIN" get --id "${lv#ngv-aside-}" 2>/dev/null </dev/null | grep -qx "volume [^ ]* in $T"; then
			mine="$mine $lv"
		else
			others="$others $lv"
		fi
	done
	if [ -n "$mine" ]; then
		# shellcheck disable=SC2086 # the copies' names, one word each
		nx volume aside remove $mine
		say "$OUT" >>"$S/cleanup.out"
		[ "$CODE" = 0 ] || { say "   volume aside remove of the tenant's copies exited $CODE: $(say "$OUT" | grep -E -m3 'refused|not removed' | one 300)"; return 1; }
	fi
	nx volume aside list
	o=$(say "$OUT" | grep -F " of tenant $T (")
	[ -z "$o" ] || { say "   volume aside list still names a copy of $T: $(say "$o" | one 200)"; return 1; }
	for lv in $keep; do
		lvs "$vg/$lv" >/dev/null 2>&1 || { say "   the clean-up removed $lv, a copy set aside that was not of $T"; return 1; }
	done
	say "   its copies set aside removed by volume aside remove: $(say "$mine" | wc -w | tr -d ' '); copies of others kept: $(say "$others" | wc -w | tr -d ' '); $(say "$OUT" | grep -m1 '^free room')"
}
# memline: each workload of the tenant with its sandbox cgroup's memory.current in MiB, and what it
# declared.
memline() {
	local w id cur dec f out=""
	set +f # the cgroup paths are patterns
	for w in $(workloads); do
		id=$(vf "$w" instance.id)
		cur=""
		[ -n "$id" ] && for f in /sys/fs/cgroup/nextgen/*/"$id"*/memory.current /sys/fs/cgroup/nextgen/"$id"*/memory.current; do
			[ -r "$f" ] && cur=$(cat "$f") && break
		done
		dec=$("$BIN" get workload "$w" --tenant "$T" --field memory 2>/dev/null </dev/null | unq)
		if [ -n "$cur" ]; then cur="$((cur / 1048576)) MiB"; else cur=unread; fi
		out="${out:+$out; }$w $cur of $((${dec:-0} / 1048576)) MiB declared"
	done
	set -f
	say "$out"
}
# upline: together's line for the service: its verdict, (a), (b), whether a start that failed
# failed for room, the seconds, and what was seen.
upline() {
	local room=no v=${VERDICT:-starts}
	case " $DIAG " in *":R0106 "* | *":R0108 "*) room=yes ;; esac
	case "$NOTE $(cat "$S/apply.out" 2>/dev/null)" in *"no room to make it"* | *"out of memory"*) room=yes ;; esac
	[ "$v" = starts ] && room=no
	printf 'UP\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$NAME" "$v" "$A" "$BV" "$room" "${SECS% }" "$(say "${NOTE:--}" | one 400)"
}
# stop VERDICT: the row with the step that failed, then the cleanup.
stop() {
	VERDICT=$1
	seen
	lastlines
	say "FAIL shadow $NAME: $VERDICT"
	if [ "$PHASE" = up ]; then upline; else row; fi
	cleanup || exit 3
	exit 0
}
# allready SECS: until every workload of the tenant is ready.
allready() {
	local end=$((SECONDS + $1)) w ok
	while :; do
		ok=1
		for w in $(workloads); do [ "$(vf "$w" ready)" = ready ] || ok=0; done
		[ "$ok" = 1 ] && [ -n "$(workloads)" ] && return 0
		[ $SECONDS -lt $end ] || return 1
		sleep 3
	done
}

# measure: together's whole, after SHADOW_IDLE s at rest and over one more minute.
measure() {
	local cg=/sys/fs/cgroup srv agt gwy sbx l1 l2 u1 u2 a1 a2 g1 g2 b1 b2 t1 t2 busy su au gu bu load mt mu ma mavail sb sm am gm anon rss n e svcs="" vg vsz=0 vfr=0
	srv=$cg/system.slice/nextgen-server.service agt=$cg/system.slice/nextgen-agent.service gwy=$cg/system.slice/nextgen-gateway.service sbx=$cg/nextgen
	usec() { awk '$1 == "usage_usec" { print $2 }' "$1/cpu.stat" 2>/dev/null; }
	cmib() { if [ -r "$1/memory.current" ]; then say $(($(cat "$1/memory.current") / 1048576)); else say -; fi; }
	amib() { awk '$1 == "anon" { a = int($2 / 1048576) } END { print (a == "" ? "-" : a) }' "$1/memory.stat" 2>/dev/null; }
	pc() { awk -v a="$1" -v b="$2" -v w="$(((t2 - t1) / 1000))" 'BEGIN { if (a == "" || b == "") print "-"; else printf "%.1f", 100 * (b - a) / w }'; }
	sleep "${SHADOW_IDLE:-60}"
	l1=$(head -1 /proc/stat) u1=$(usec "$srv") a1=$(usec "$agt") g1=$(usec "$gwy") b1=$(usec "$sbx") t1=$(date +%s%N)
	sleep 60
	l2=$(head -1 /proc/stat) u2=$(usec "$srv") a2=$(usec "$agt") g2=$(usec "$gwy") b2=$(usec "$sbx") t2=$(date +%s%N)
	# /proc/stat's cpu line: user nice system idle iowait irq softirq steal (guest is in user)
	busy=$(printf '%s\n%s\n' "$l1" "$l2" | awk '{ idle = $5 + $6; tot = 0; for (i = 2; i <= 9; i++) tot += $i; if (NR == 1) { i0 = idle; t0 = tot } else printf "%.1f", 100 * (1 - (idle - i0) / (tot - t0)) }')
	su=$(pc "$u1" "$u2") au=$(pc "$a1" "$a2") gu=$(pc "$g1" "$g2") bu=$(pc "$b1" "$b2")
	load=$(cut -d' ' -f1-3 /proc/loadavg)
	read -r mt mu ma < <(free -m | awk '$1 == "Mem:" { print $2, $3, $7 }')
	mavail=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
	sb=$(cmib "$sbx") sm=$(cmib "$srv") am=$(cmib "$agt") gm=$(cmib "$gwy")
	# memory.current counts the page cache a cgroup caused, such as an image's layers the agent
	# unpacked; anon is its processes' own. Each sandbox's runsc parent is in the agent's unit.
	anon="$(amib "$srv") $(amib "$agt") $(amib "$gwy") $(amib "$sbx")"
	rss=$(ps -C runsc -o rss= 2>/dev/null | awk '{ s += $1 } END { print int(s / 1024) }')
	for n in $SHADOW_ARG; do
		svcvars "$n"
		e=$(memline)
		svcs="${svcs:+$svcs; }$n: ${e:-no workload}"
	done
	vg=$(sed -n 's/^NEXTGEN_VOLUME_GROUP=//p' /etc/nextgen/agent.env 2>/dev/null | tail -1 | tr -d '"')
	[ -n "$vg" ] && read -r vsz vfr < <(vgs --noheadings --units m --nosuffix -o vg_size,vg_free "$vg" 2>/dev/null | awk '{ print int($1), int($2) }')
	say "   memory: $mt MiB, $mu used, $mavail available (MemAvailable; free -m says $ma)"
	say "   the sandboxes' cgroup $sb MiB in all; the control plane's unit $sm MiB; the agent's unit $am MiB; the gateway's unit $gm MiB (memory.current, which counts page cache; anon: the server, the agent, the gateway and the sandboxes $anon MiB); the runsc processes outside the sandboxes' cgroups $rss MiB RSS"
	say "   each workload: ${svcs:-none}"
	say "   load $load; CPU busy over one minute at rest: the node $busy% of its CPUs; of one core, the server $su%, the agent $au%, the gateway $gu%, the sandboxes $bu%"
	say "   volume group ${vg:-none}: $((vsz - vfr)) MiB used of $vsz MiB"
	printf 'MEASURE\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$mt" "$mu" "$mavail" "$sb" "$sm" "$am" "$gm" "${svcs:--}" "$load" "$busy" "$su" "$au" "$gu" "$bu" "$((vsz - vfr))" "$vsz" "$anon" "$rss"
}

case $PHASE in
measure)
	measure
	exit 0
	;;
avail)
	sleep "${SHADOW_SETTLE:-30}"
	printf 'AVAIL\t%s\n' "$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)"
	exit 0
	;;
down)
	mkdir -p "$S"
	cleanup || exit 3
	exit 0
	;;
esac

BLOCKED=$(ex1 blocked)
if [ -n "$BLOCKED" ]; then
	VERDICT="blocked: needs $BLOCKED"
	A="not run" BV="not run" C="not run" D="not run" E="not run"
	say "SKIP shadow $NAME: blocked: needs $BLOCKED"
	row
	exit 0
fi

# What an earlier run left in the tenant; a clean-up that does not hold stops the run.
cleanup >"$S/cleanup-before.out" || { say "FAIL shadow $NAME: the clean-up before the run did not hold: $(tail -1 "$S/cleanup-before.out" | one 300)"; exit 3; }
printf 'export const t = tenant("%s", { description: "the home in shadow: one service from its public image" });\n' "$TN" >"$S/tenant.ts"
nx apply -f "$S/tenant.ts" --tenant root --no-wait
[ "$CODE" = 0 ] || { NOTE="the tenant: $(say "$OUT" | one 200)"; stop "fails: the tenant was not made"; }
ex secret | while read -r sname sfield; do
	nx secret generate "$sname" "$sfield" --tenant "$T"
	[ "$CODE" = 0 ] || say "   secret generate $sname $sfield: $(say "$OUT" | one 200)"
done

# (a) starts
tick
nx apply -f "$S/service.ts" --tenant "$T" --wait
say "$OUT" >"$S/apply.out"
READY=$(ex1 ready)
if [ "$CODE" != 0 ] || ! allready "${READY:-300}"; then
	took a
	A="no (apply exit $CODE)"
	NOTE="apply: $(say "$OUT" | grep -E -m2 '^(error|image |[A-Z][0-9]{4} )' | one 400) ... $(say "$OUT" | tail -2 | one 200)"
	stop "fails at (a) starts"
fi
took a
A="yes ($(workloads | wc -l | tr -d ' ') ready)"
say "PASS shadow $NAME (a) starts: apply --wait exit 0 and every workload ready ($(workloads | paste -sd' ' -))"
# The image reference: tag, or a digest that is an index (the node runs another) or a manifest.
for w in $(workloads); do
	ref=$("$BIN" get workload "$w" --tenant "$T" --field image 2>/dev/null </dev/null | unq)
	run=$(vf "$w" image_digest)
	case $ref in
	*@sha256:*) if [ -n "$run" ] && [ "${ref##*@}" != "$run" ]; then k="index digest"; else k="manifest digest"; fi ;;
	*) k=tag ;;
	esac
	why=$(ex ref | awk -v w="$w" '$1 == w { $1 = ""; sub(/^ /, ""); print }' | head -1)
	IMG="${IMG:+$IMG; }$w: $k${why:+ ($why)}"
done

# (b) answers
tick
set -- $(ex1 answer)
if [ $# -ge 4 ]; then
	aw=$1 ap=$2 apath=$3 ast=$4
	shift 4
	atext=$*
	addr=$(vf "$aw" address)
	end=$((SECONDS + 60)) got=""
	while :; do
		got=$(curl -sS -o "$S/answer.body" -w '%{http_code}' -m 10 "http://[$addr]:$ap$apath" 2>"$S/answer.err")
		if [ "$got" = "$ast" ] && { [ -z "$atext" ] || grep -qF -- "$atext" "$S/answer.body"; }; then
			BV="yes ($ast${atext:+ with the text $atext}, straight to the instance)"
			break
		fi
		[ $SECONDS -lt $end ] || { BV="no (got ${got:-nothing}: $(head -c 120 "$S/answer.body" "$S/answer.err" 2>/dev/null | one 160))"; break; }
		sleep 3
	done
	set -- $(ex1 route)
	if [ "${BV%% *}" = yes ] && [ $# -ge 3 ]; then
		gw=$("$BIN" get gateway home --tenant root --field address 2>/dev/null </dev/null | unq)
		"$BIN" authority root >"$S/root.pem" 2>/dev/null </dev/null
		case $gw in *:*) gwr="[$gw]" ;; *) gwr=$gw ;; esac
		got=$(curl -sS -o /dev/null -w '%{http_code}' -m 10 --cacert "$S/root.pem" --resolve "$1:443:$gwr" "https://$1$2" 2>"$S/route.err")
		if [ "$got" = "$3" ]; then BV="$BV; $3 through the gateway"; else BV="no through the gateway (got ${got:-nothing}: $(one 160 <"$S/route.err"))"; fi
	fi
	took b
	# Together records a service that starts and does not answer, and leaves it up.
	case $BV in
	yes*) say "PASS shadow $NAME (b) answers: $BV" ;;
	*) [ "$PHASE" = up ] && say "   (b) answers: $BV" || stop "fails at (b) answers" ;;
	esac
else
	BV="not asked (no answer line)"
fi
# together: (a) and (b) once, and the service stays up.
if [ "$PHASE" = up ]; then
	seen
	upline
	exit 0
fi

# The marker, by the way expect names.
set -- $(ex1 marker)
MK=${1:-none}
MARGS=("$@")
mwrite() { # mwrite VALUE
	case $MK in
	file)
		local id
		id=$(vid "${MARGS[1]}")
		[ -n "$id" ] && [ -d "$ADIR/volumes/$id/data" ] || return 1
		say "$1" >"$ADIR/volumes/$id/data/.shadow-marker" && sync
		;;
	sql)
		local a
		a=$(vf "${MARGS[1]}" address)
		"$BIN" secret reveal "${MARGS[4]}" "${MARGS[5]}" --tenant "$T" 2>/dev/null </dev/null | (umask 077 && sed 's/^/*:*:*:*:/' >"$S/pgpass") || return 1
		PGPASSFILE=$S/pgpass PGCONNECT_TIMEOUT=10 psql -X -q -v ON_ERROR_STOP=1 "host=$a port=5432 user=${MARGS[2]} dbname=${MARGS[3]}" \
			-c "CREATE TABLE IF NOT EXISTS shadow_marker (v text); DELETE FROM shadow_marker; INSERT INTO shadow_marker VALUES ('$1');" >"$S/psql.out" 2>&1
		;;
	http)
		local a
		a=$(vf "${MARGS[1]}" address)
		curl -fsS -m 10 -X PUT --data "$1" "http://[$a]:${MARGS[2]}${MARGS[3]}" >/dev/null 2>"$S/http.err"
		;;
	esac
}
mread() { # prints the marker read back
	case $MK in
	file)
		local id
		id=$(vid "${MARGS[1]}")
		cat "$ADIR/volumes/$id/data/.shadow-marker" 2>/dev/null
		;;
	sql)
		local a
		a=$(vf "${MARGS[1]}" address)
		PGPASSFILE=$S/pgpass PGCONNECT_TIMEOUT=10 psql -X -q -t -A "host=$a port=5432 user=${MARGS[2]} dbname=${MARGS[3]}" -c "SELECT v FROM shadow_marker" 2>>"$S/psql.out"
		;;
	http)
		local a
		a=$(vf "${MARGS[1]}" address)
		curl -fsS -m 10 "http://[$a]:${MARGS[2]}${MARGS[4]}" 2>/dev/null | grep -o 'shadow-[0-9a-z-]*' | tail -1
		;;
	esac
}
# mwait VALUE SECS: until the marker reads VALUE (a database may take a while after a start).
mwait() {
	local end=$((SECONDS + $2))
	until [ "$(mread)" = "$1" ]; do
		[ $SECONDS -lt $end ] || return 1
		sleep 3
	done
}

if [ "$MK" = none ]; then
	C="no data" D="no data"
else
	# (c) the marker through a restart by one harmless change
	tick
	M1=shadow-$(date +%s)-one
	end=$((SECONDS + 90))
	until mwrite "$M1"; do
		[ $SECONDS -lt $end ] || { took c; C="no (the marker was not written: $(tail -c 200 "$S/psql.out" "$S/http.err" 2>/dev/null | one 200))"; stop "fails at (c) restart"; }
		sleep 3
	done
	RW=$(ex1 restart)
	if [ -n "$RW" ]; then
		G0=$(vf "$RW" instance.generation)
		printf 'import "./service.ts";\nconst w = objects("workload").filter(function (h) { return h.name === "%s"; })[0];\nconst e = {};\nconst f = w.fields.env || {};\nfor (const k in f) e[k] = f[k];\ne.SHADOW_RESTART = "%s";\noverride(w, { env: e });\n' "$RW" "$M1" >"$S/restart.ts"
		nx apply -f "$S/restart.ts" --tenant "$T" --wait
		say "$OUT" >"$S/restart.out"
		end=$((SECONDS + 300))
		until [ "$(vf "$RW" instance.generation)" != "$G0" ] && allready 5; do
			[ $SECONDS -lt $end ] || { took c; C="no (no new generation ready: apply exit $CODE, $(say "$OUT" | tail -2 | one 200))"; stop "fails at (c) restart"; }
			sleep 3
		done
		if ! mwait "$M1" 120; then
			took c
			C="no (read back \"$(mread | one 80)\", want $M1)"
			stop "fails at (c) restart"
		fi
		took c
		C="yes (generation $G0 to $(vf "$RW" instance.generation), the marker the same)"
		say "PASS shadow $NAME (c) restart: the marker written, $RW restarted by one changed setting (generation $G0 to $(vf "$RW" instance.generation)), the marker read back the same"
	else
		C="not asked (no restart line)"
	fi

	# (d) the marker through backup now and a restore of the volume's set
	tick
	BVOL=$(ex1 volume)
	[ -n "$BVOL" ] || { [ "$MK" = file ] && BVOL=${MARGS[1]}; }
	if [ -z "$BVOL" ]; then
		D="not asked (no volume line)"
	else
		mwrite "$M1" || { took d; D="no (the marker was not written)"; stop "fails at (d) restore"; }
		nx backup now "$BVOL" --tenant "$T" --timeout 5m
		say "$OUT" >"$S/now.out"
		[ "$CODE" = 0 ] || { took d; D="no (backup now exit $CODE: $(say "$OUT" | tail -2 | one 200))"; stop "fails at (d) restore"; }
		BID=$(say "$OUT" | sed -n "s/^\($TN\/\)\{0,1\}$BVOL: backup \([^ ]*\) taken .*/\2/p" | head -1)
		SETL=$(say "$OUT" | sed -n 's/^its backup set: \(.*\), on node .*/\1/p' | head -1)
		MEMBERS=$(say "${SETL:-$BVOL}" | tr -d , | sed "s/$TN\///g")
		[ -n "$BID" ] || { took d; D="no (backup now printed no backup of $BVOL: $(say "$OUT" | one 200))"; stop "fails at (d) restore"; }
		M2=shadow-$(date +%s)-two
		mwrite "$M2" && [ "$(mread)" = "$M2" ] || { took d; D="no (the second marker was not written)"; stop "fails at (d) restore"; }
		# shellcheck disable=SC2086 # the set's volumes, one word each
		nx volume restore $MEMBERS --tenant "$T" --from "$BID" --timeout 10m
		say "$OUT" >"$S/restore.out"
		[ "$CODE" = 0 ] || { took d; D="no (volume restore exit $CODE: $(say "$OUT" | tail -2 | one 200))"; stop "fails at (d) restore"; }
		allready 300 || { took d; D="no (not every workload ready 300 s after the restore)"; stop "fails at (d) restore"; }
		if ! mwait "$M1" 120; then
			took d
			D="no (read back \"$(mread | one 80)\" after the restore, want the first marker $M1)"
			stop "fails at (d) restore"
		fi
		took d
		D="yes (backup ${BID:0:8} of $MEMBERS; marker changed; restored; the first marker back)"
		say "PASS shadow $NAME (d) restore: backup now of $BVOL (set: $MEMBERS), the marker changed, volume restore to backup ${BID:0:8}, the first marker read back"
	fi
fi

# (e) memory at rest
tick
sleep "${SHADOW_IDLE:-60}"
E=$(memline)
took e
say "PASS shadow $NAME (e) memory at rest after ${SHADOW_IDLE:-60} s: $E"

seen
nx problems --tenant "$T"
pr=$(say "$OUT" | grep -E '^[A-Z][0-9]{4} ' | one 300)
[ -n "$pr" ] && NOTE="${NOTE:+$NOTE; }problems: $pr"
row
cleanup || exit 3
exit 0
