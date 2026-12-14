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
#   bash scripts/shadow.sh table              the rows as a markdown table
#
# From the environment, none of them printed:
#   SHADOW_NODE_SSH    the node: a fresh Ubuntu 24.04 amd64 machine with an empty second disk;
#                      root through sudo -n. 4 GiB and 2 CPUs ran three services one after another.
#   SHADOW_TARGET_SSH  a second machine for the backup target (setup only)
#   SHADOW_SSH_CONFIG  optional: the ssh configuration file both are read from
#   SHADOW_DISK        optional: the node's empty disk for install --data (default /dev/sdb)
#   SHADOW_TARGET_NAME optional: how the node reaches the target (default: its alias's HostName)
#   SHADOW_BUNDLE      optional: a bundle built already (scripts/first/bundle.sh)
#   SHADOW_ROWS        the rows file, outside the repository or in a path git ignores; needed
#                      by a service run and by table. The rows name services: keep them private.
#   SHADOW_IDLE        optional: seconds idle before memory is read (default 60)
# Without SHADOW_NODE_SSH it prints SKIP for each step, naming the variables, and exits 0; setup
# needs SHADOW_TARGET_SSH too. It refuses a node marked live (/etc/nextgen/live). It never makes,
# starts, stops or deletes a machine.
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
# workloads and volumes deleted, the volumes' data with them (it is a test node), so the next
# service starts clean. The tenant and its secrets stay, since this stage deletes neither. A
# service with no marker skips (c) and (d). The script exits 0 when every row is not a fail.
set -u
set -f # a path in expect is a word, never a pattern

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-shadow
COLS="when	service	kind	verdict	starts	answers	restart	restore	memory	image	changes	diagnoses	seconds	note"

# ---- the laptop's half ----
if [ "${SHADOW_INSIDE:-0}" != 1 ]; then
	case "${1:-}" in
	setup | "") ;;
	*) [ -n "${SHADOW_ROWS:-}" ] || { [ -z "${SHADOW_NODE_SSH:-}" ] && [ "$1" != table ]; } || { say "set SHADOW_ROWS to the rows file: the rows name services, so keep it outside the repository" >&2; exit 2; } ;;
	esac
	if [ "${1:-}" = table ]; then
		[ -s "$SHADOW_ROWS" ] || { say "no rows yet" >&2; exit 1; }
		awk -F'\t' '{ gsub(/\|/, "\\|"); s = "|"; for (i = 1; i <= NF; i++) s = s " " $i " |"; print s
			if (NR == 1) { s = "|"; for (i = 1; i <= NF; i++) s = s "---|"; print s } }' "$SHADOW_ROWS"
		exit 0
	fi
	[ $# -gt 0 ] || { say "usage: bash scripts/shadow.sh setup | DIR... | table" >&2; exit 2; }
	if [ -z "${SHADOW_NODE_SSH:-}" ] || { [ "$1" = setup ] && [ -z "${SHADOW_TARGET_SSH:-}" ]; }; then
		for a in "$@"; do say "SKIP shadow $(basename "$a"): SHADOW_NODE_SSH (and for setup SHADOW_TARGET_SSH) are not set: no node installed by the pages and no machine for the backup target"; done
		exit 0
	fi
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
	inside() { sn "sudo -n env SHADOW_INSIDE=1 SHADOW_PHASE='$1' SHADOW_ARG='${2:-}' SHADOW_DISK=${SHADOW_DISK:-/dev/sdb} SHADOW_IDLE=${SHADOW_IDLE:-60} bash $RD/shadow.sh"; }
	if [ "$1" = setup ]; then
		if [ -n "${SHADOW_BUNDLE:-}" ]; then
			BUNDLE=$SHADOW_BUNDLE
		else
			BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --arch "$ARCH" --out "$W" 2>"$W/bundle.err" | tail -1)
		fi
		[ -f "$BUNDLE" ] || lfail setup "no bundle: $(tail -3 "$W/bundle.err" 2>/dev/null)"
		sn "rm -rf $RD/nextgen $RD/b.tar.gz && cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" || lfail setup "copying the bundle"
		inside setup || lfail setup "the node's setup failed, above"
		if ! sn "sudo -n nextgen get backup_target default --tenant root" >/dev/null 2>&1; then
			TNAME=${SHADOW_TARGET_NAME:-$(ssh "${SSHO[@]}" -G "$SHADOW_TARGET_SSH" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')}
			[ -n "$TNAME" ] || lfail setup "no name for the target: set SHADOW_TARGET_NAME"
			BAK_TARGET_SSH=$SHADOW_TARGET_SSH BAK_SSH_CONFIG=${SHADOW_SSH_CONFIG:-} bash "$ROOT/scripts/home-trial/backup-target.sh" target up --dir "$W/target" --name "$TNAME" --yes >"$W/target-up.out" 2>&1 ||
				lfail setup "backup-target.sh target up: $(tail -3 "$W/target-up.out")"
			TPORT=$(sed -n 's/^PORT=//p' "$W/target/target.env")
			{ sn "mkdir -p $RD/target && cat >$RD/target/credential && chmod 600 $RD/target/credential" <"$W/target/credential" &&
				sn "cat >$RD/target/ca.pem" <"$W/target/ca.pem" &&
				printf 'https://%s:%s/cluster\n' "$TNAME" "$TPORT" | sn "cat >$RD/target/address"; } || lfail setup "copying the target's credential and authority to the node"
			inside target || lfail setup "backup target set, above"
		else
			say "   a backup target is declared already: kept"
		fi
		say "PASS shadow setup: the node is installed by the pages, with a place for volumes and a backup target"
		rm -rf "$W"
		exit 0
	fi
	[ -s "$SHADOW_ROWS" ] || { mkdir -p "$(dirname "$SHADOW_ROWS")" && say "$COLS" >"$SHADOW_ROWS"; } || lfail rows "cannot write the rows file"
	n=0 bad=0
	for d in "$@"; do
		d=${d%/}
		name=$(basename "$d")
		case $name in *[!a-z0-9-]* | "") lfail "$name" "a service folder's name is lowercase letters, digits and hyphens" ;; esac
		[ -f "$d/expect" ] || lfail "$name" "no expect file in the folder"
		grep -q '^blocked ' "$d/expect" || [ -f "$d/service.ts" ] || lfail "$name" "no service.ts in the folder"
		sn "rm -rf $RD/svc/$name && mkdir -p $RD/svc/$name" && COPYFILE_DISABLE=1 tar -C "$d" -cf - --exclude '._*' . | sn "tar -C $RD/svc/$name --warning=no-unknown-keyword -xf -" || lfail "$name" "copying the folder to the node"
		say ""
		say "== $name"
		inside svc "$name" | tee "$W/$name.out"
		row=$(sed -n 's/^ROW	//p' "$W/$name.out" | tail -1)
		[ -n "$row" ] || row="$(date -u +%FT%TZ)	$name	-	fails: the node's half printed no row	-	-	-	-	-	-	-	-	-	$(grep -v '^ROW' "$W/$name.out" | tail -2 | tr '\t\n' '  ' | cut -c1-300)"
		say "$row" >>"$SHADOW_ROWS"
		n=$((n + 1))
		case $(say "$row" | cut -f4) in fails*) bad=$((bad + 1)) ;; esac
	done
	rm -rf "$W"
	say ""
	say "shadow: $n rows written, $bad of them fails"
	[ "$bad" = 0 ]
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
svc) ;;
*)
	say "FAIL: unknown phase ${SHADOW_PHASE:-}" >&2
	exit 1
	;;
esac

NAME=$SHADOW_ARG S=$RD/svc/$NAME TN=sh-$NAME T=root/sh-$NAME
EX=$S/expect
ex() { sed 's/#.*//' "$EX" | awk -v k="$1" '$1 == k { $1 = ""; sub(/^ /, ""); print }'; } # every value of key k
ex1() { ex "$1" | head -1; }
KIND=$(ex1 kind)
# The row's fields: each step's verdict, its seconds, and what was seen.
A="-" BV="-" C="-" D="-" E="-" DIAG="" SECS="" NOTE="" IMG="" VERDICT=""
CHANGES=$(ex change | paste -sd ';' - | sed 's/;/; /g')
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
# cleanup: everything in the tenant this stage can delete: its routes, workloads and volumes,
# the volumes' data with them (a test node). The tenant and its secrets stay: delete refuses a
# tenant in this stage (P0504) and no command deletes a secret, so a later run of the same folder
# finds the tenant empty and generates new versions of its secrets.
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
	say "   the tenant $T emptied: its routes, workloads and volumes deleted (the tenant and its secrets stay: this stage deletes neither)"
}
# stop VERDICT: the row with the step that failed, then the cleanup.
stop() {
	VERDICT=$1
	seen
	lastlines
	say "FAIL shadow $NAME: $VERDICT"
	row
	cleanup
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

BLOCKED=$(ex1 blocked)
if [ -n "$BLOCKED" ]; then
	VERDICT="blocked: needs $BLOCKED"
	A="not run" BV="not run" C="not run" D="not run" E="not run"
	say "SKIP shadow $NAME: blocked: needs $BLOCKED"
	row
	exit 0
fi

cleanup >/dev/null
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
		if [ "$got" = "$ast" ] && { [ -z "$atext" ] || grep -qF -- "$atext" "$S/answer.body"; }; then break; fi
		[ $SECONDS -lt $end ] || { took b; BV="no (got ${got:-nothing}: $(head -c 120 "$S/answer.body" "$S/answer.err" 2>/dev/null | one 160))"; stop "fails at (b) answers"; }
		sleep 3
	done
	BV="yes ($ast${atext:+ with the text $atext}, straight to the instance)"
	set -- $(ex1 route)
	if [ $# -ge 3 ]; then
		gw=$("$BIN" get gateway home --tenant root --field address 2>/dev/null </dev/null | unq)
		"$BIN" authority root >"$S/root.pem" 2>/dev/null </dev/null
		case $gw in *:*) gwr="[$gw]" ;; *) gwr=$gw ;; esac
		got=$(curl -sS -o /dev/null -w '%{http_code}' -m 10 --cacert "$S/root.pem" --resolve "$1:443:$gwr" "https://$1$2" 2>"$S/route.err")
		[ "$got" = "$3" ] || { took b; BV="no through the gateway (got ${got:-nothing}: $(one 160 <"$S/route.err"))"; stop "fails at (b) answers"; }
		BV="$BV; $3 through the gateway"
	fi
	took b
	say "PASS shadow $NAME (b) answers: $BV"
else
	BV="not asked (no answer line)"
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
E=""
set +f # the cgroup paths are patterns
for w in $(workloads); do
	id=$(vf "$w" instance.id)
	cur=""
	for f in /sys/fs/cgroup/nextgen/*/"$id"*/memory.current /sys/fs/cgroup/nextgen/"$id"*/memory.current; do
		[ -r "$f" ] && cur=$(cat "$f") && break
	done
	dec=$("$BIN" get workload "$w" --tenant "$T" --field memory 2>/dev/null </dev/null | unq)
	if [ -n "$cur" ]; then cur="$((cur / 1048576)) MiB"; else cur=unread; fi
	E="${E:+$E; }$w $cur of $((${dec:-0} / 1048576)) MiB declared"
done
took e
say "PASS shadow $NAME (e) memory at rest after ${SHADOW_IDLE:-60} s: $E"

seen
nx problems --tenant "$T"
pr=$(say "$OUT" | grep -E '^[A-Z][0-9]{4} ' | one 300)
[ -n "$pr" ] && NOTE="${NOTE:+$NOTE; }problems: $pr"
row
cleanup
exit 0
