#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2319 # commands quoted to run on the machine; res takes $? of the condition, expanded before its words
# raise-rehearsal.sh: the standing install's raise, rehearsed on a test machine
# (plans/carry-forward.md, "Build log: the rehearsal of release 10 under data"). The stand runs
# at an earlier release with its apps and data, is raised to this tree's release with its store
# kept, then rebooted, its agent restarted, and a recovery drill run. Each part uses
# scripts/home-stand.sh exactly as the standing install does, given this machine and a folder of
# this run's own in place of the standing install's.
#
#   REHEARSAL_SSH="ssh [OPTIONS] HOST" REHEARSAL_OLD_TREE=DIR scripts/raise-rehearsal.sh
#
# REHEARSAL_SSH reaches a clean test machine as a user with passwordless sudo, such as
# "ssh -F CONFIG HOST": Linux with runsc, skopeo and umoci (scripts/stage4-vm.sh install) and a
# volume group REHEARSAL_VG (default nextgen, the stand's) with no logical volume of nextgen's.
# With none, every part prints SKIP and the script exits 0. REHEARSAL_OLD_TREE is the earlier
# release's experiments/first-build, made with `git archive COMMIT experiments/first-build`
# (release 9 is ad90aba). Neither is read from experiments/local.env, whose TRIAL_SSH names the
# standing install: the script refuses a host that resolves to the same name as TRIAL_SSH does.
# home-stand.sh is run with TRIAL_SSH set to HOST, through an ssh that takes the OPTIONS, and
# with HOME_STAND_DIR set to a folder under this run's work folder; both are checked before
# each run. Nothing the script prints names the machine or its address.
#
#   H.1  home-stand.sh up from the old tree; check passes; the count the app holds, each
#        instance's execution (identity and generation) and start, the cluster version; no
#        R0601 is open and the diagnosis history holds none (the sign-in controller read the test
#        provider at every start of the server)
#  H.1d  before the raise, one more workload in the stand's tenant, digest, whose image is
#        busybox declared by its index digest (as the household apps are declared): it runs
#        under the old release, and whether the old agent's cache holds the index is said; and
#        one volume, rehearsal-idle, declared with no period and mounted by nothing, as a
#        household app's volume is a volume whose declaration home-stand.sh never applies again
#  H.1b  a backup target on the machine's loopback: restic's REST server 0.15.0 (its pinned
#        SHA-256), https under a certificate made here for 127.0.0.1, append-only, private
#        repositories, run as a transient unit, and declared as backup-node.sh declares it (the
#        secret backup-target, then backup_target default); the stand's two volumes, pg-data and
#        pg-dumps, whose workloads pg-backup's declared call to pg joins, each get a first backup
#        under the old release
#  H.1s  the store's own backup, the old release's backup.sh to a folder on the machine, run once
#        just before the raise, so the old release's log snapshot is the newest, at or near the
#        applied index, as on an install whose backup ran shortly before its raise
#        (plans/release-12.md, "Build log: the standing install's raise, and the start that
#        refused"); its snapshot index and the applied index are said
#   H.2  home-stand.sh up from this tree on the same machine: its lines about the store, and the
#        server's plan (one finalize entry); check passes, and the count goes on; which instances
#        kept their execution and start and which were started again, with the decision's
#        reason; the cluster version is this release's; `controllers` lists ten; no undeclared
#        read. Read once, not checked: whether wireguard-tools is on the machine, and the agent's
#        lines about the path since the raise, word for word. Then the five readings
#        (plans/release-12.md, "What the standing install needs"), each a PASS or FAIL line of its
#        own: `ip link show nextgen-wg` fails; `nft list table inet nextgen-path` fails; no UDP
#        socket on 51820; every instance kept its execution and start through the raise, or the
#        ones that did not are named with the decision's reason; `status` reads undeclared_reads 0.
#        Before up, the agent is held at the old release through the raise, as the standing
#        install takes the control plane first and the agent after it: the old binary is kept
#        beside (/var/tmp/rehearsal-agent-old) and a drop-in of this script's starts it with the
#        new unit's flags, so install's restart of the agent starts the old agent. Then, from 12
#        to 13 only, the server's plan: the two defaults changed with "objects keep their
#        values", newest_set, R0119, R0113 reworded, the declarations of two controllers changed,
#        no new kind, in the 16 lines plans/release-13.md, "Build log: D", counts. Every volume
#        reads, at the finalize entry's index, the backup_every and backup_keep it read under the
#        old release, and the volume up does not declare again reads them after up too; what up's
#        own apply of the stand's declarations did to the stand's two volumes is said. No
#        diagnosis is open after the raise that was not open before it. The first start under the
#        new release had the stand's test settings in its environment, as the H.2s watcher reads
#        it before its stop: without them a start is harmless only until the sign-in controller's
#        next read of the test provider, one check period (10 min) after its last, which this
#        rehearsal does not reach; and no R0601 is open and the history holds none. The agent's process runs the old binary and its session is at the
#        old release's protocol. No volume is frozen: a write to each volume the node mounts ends
#        within 10 s
#  H.2s  a stop straight after the first start under the new release: before up, a watcher on the
#        machine (a transient unit) follows the server's journal to that start's finalize line,
#        waits with systemctl start for systemd to say the unit started, and restarts it at once,
#        as install.sh's second restart did. The milliseconds from systemd's Started to its
#        Stopping must be under 100, and the next start read "last stop: clean". After up, five
#        times, each after systemctl reset-failed: a restart, then
#        another as soon as it returns, when the controllers' first passes still read. Then: no
#        start since the raise refused the store, none said the store did not stop cleanly, and
#        every start after the first under the new release read "last stop: clean". A refusal is
#        printed word for word in the FAIL line
#  H.2k  the server killed with SIGKILL while the old release's log snapshot of H.1s is still the
#        newest: systemd starts it again, which rebuilds from that snapshot and the log after it,
#        the finalize entry included, and serves; its lines about the rebuild word for word; check
#        passes, the count goes on, and every instance kept its execution and start
#  H.2b  while the agent is still the old release's: the stand's two volumes declared with
#        backup_every 2m (a put with postgres.json's fields and that one more), so a run comes
#        due; each is backed up alone, as before: two runs at two times, no record names a set,
#        each decision "orders run" and none "orders set run"
#  H.2a  the agent's unit restarted with the drop-in taken away, so this tree's agent starts
#        under this tree's unit, which carries T2's ExecStopPost thaw: every sandbox kept, the
#        session at this release's protocol; the next due run of the two volumes is one set: both
#        records name one set and one time, and one decision "orders set run"; the agent's line
#        of the milliseconds frozen is printed; no volume is frozen. Then postgres.json is
#        applied again, as up applies it, and the two volumes are back at their default period
#   H.3  the machine rebooted; once ssh answers, reads only: every instance runs, check --wait
#        passes and the count goes on; the agent's log lines about images since the boot; the
#        seconds from the kernel's start to the page's first 200. The five readings again, the
#        fourth as a reboot allows: no sandbox outlives the boot, so each instance was started
#        again once, at the next generation, and the decision's reason names the node's restart;
#        no volume is frozen
#  H.3d  the agent's lines about the digest image after the boot, word for word: digest runs
#        again from the old agent's cache; a refusal stops the script there
#   H.4  the agent's unit restarted alone: the instances run, each with the execution and start
#        it had before, and check passes; no volume is frozen
#   H.5  the standing install's recovery drill: backup.sh to a folder on the machine, then
#        scripts/home-trial/restore-drill.sh on it into a scratch folder: rc 0
# Then home-stand.sh down --yes --volumes, the target, the kept binary and the drop-in removed,
# and the machine is clean as at the start. The machine also needs restic (apt-get install
# restic), curl and openssl.
#
# A raise the new build refuses, or an instance that does not come back (H.2 to H.4), stops the
# script there with the output, the server's and agent's journal lines, and the machine left as
# it is for a person to look at. No part runs a command on the machine to make a part pass.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
say() { printf '%s\n' "$*"; }
T0=$(date +%s)

if [ -z "${REHEARSAL_SSH:-}" ]; then
	for s in H.1 H.2 H.3 H.4 H.5; do say "SKIP $s: REHEARSAL_SSH is not set: a clean test machine reached as \"ssh [OPTIONS] HOST\""; done
	exit 0
fi
OLD=${REHEARSAL_OLD_TREE:-}
VG=${REHEARSAL_VG:-nextgen}
# busybox 1.37's index on Docker Hub, by digest, as scripts/unpack-digest.sh declares it.
DIGEST_HEX=a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
DREF=docker.io/library/busybox@sha256:$DIGEST_HEX
die() { say "FAIL $*"; exit 1; }
[ -n "$OLD" ] && [ -f "$OLD/scripts/home-stand.sh" ] && [ -f "$OLD/internal/release/release.go" ] ||
	die "REHEARSAL_OLD_TREE must be an earlier release's experiments/first-build (git archive COMMIT experiments/first-build)"
OLD=$(cd "$OLD" && pwd)
relof() { sed -n 's/^const Version = \([0-9]*\).*/\1/p' "$1/internal/release/release.go"; }
RO=$(relof "$OLD") RN=$(relof "$ROOT")
[ -n "$RO" ] && [ -n "$RN" ] && [ "$RO" -lt "$RN" ] || die "the old tree is release ${RO:-?} and this tree release ${RN:-?}: the old must be lower"

# ---- the machine, and never the standing install -------------------------------------------
read -r -a WORDS <<<"$REHEARSAL_SSH"
[ "${WORDS[0]}" = ssh ] && [ "${#WORDS[@]}" -ge 2 ] || die "REHEARSAL_SSH must read \"ssh [OPTIONS] HOST\""
HOST=${WORDS[${#WORDS[@]} - 1]}
OPTS=("${WORDS[@]:1:${#WORDS[@]}-2}")
TRIAL="" LENV=$ROOT/../local.env
# In a git worktree the ignored local.env is the main checkout's.
[ -f "$LENV" ] || LENV=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/../experiments/local.env
# shellcheck disable=SC1090
[ -f "$LENV" ] && TRIAL=$(. "$LENV" >/dev/null 2>&1; printf '%s' "${TRIAL_SSH:-}")
[ -n "$TRIAL" ] || say "note: no TRIAL_SSH in experiments/local.env, so no machine is known to refuse as the standing install"
if [ -n "$TRIAL" ]; then
	hn() { ssh -G "$@" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }'; }
	[ "$HOST" != "$TRIAL" ] && [ "$(hn ${OPTS[@]+"${OPTS[@]}"} "$HOST")" != "$(hn "$TRIAL")" ] ||
		die "refusing: REHEARSAL_SSH reaches the machine TRIAL_SSH names, the standing install"
fi
W=$(mktemp -d "${TMPDIR:-/tmp}/raise-rehearsal.XXXXXX") && W=$(cd "$W" && pwd)
mkdir -p "$W/bin"
{
	printf '#!/bin/sh\nexec /usr/bin/ssh'
	for o in ${OPTS[@]+"${OPTS[@]}"}; do printf ' %q' "$o"; done
	printf ' "$@"\n'
} >"$W/bin/ssh" && chmod 755 "$W/bin/ssh"
export PATH="$W/bin:$PATH"
LD=$W/stand
say "work folder: $W; the old tree is release $RO, this tree release $RN"
on() { ssh -o BatchMode=yes -o ConnectTimeout=5 "$HOST" "$@"; }
# root SCRIPT: a script run as root on the machine, with the read helpers below.
HELP='set -u
VG='"$VG"'
nx() { NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) /usr/local/bin/nextgen "$@" --server http://127.0.0.1:7600 2>&1; }
# inst: one line per workload: name, execution (identity-generation), sandbox pid, the
# time the sandbox was created, status, as runsc list gives them.
inst() {
	local w id g e s
	for w in page pg pg-backup app digest; do
		id=$(nx view workload $w --tenant home --field instance.id) g=$(nx view workload $w --tenant home --field instance.generation)
		e=$(printf "%s-%010d" "$id" "$g" 2>/dev/null)
		s=$(runsc --root /run/nextgen/runsc list 2>/dev/null | awk -v e="$e" "\$1 == e { print \$2, \$5, \$3 }")
		printf "%s %s %s\n" "$w" "$e" "${s:-- - absent}"
	done
}
# path: what the machine holds of the path between nodes: the exit of `ip link show` for the
# device, of `nft list table` for the table (nonft with no nft to ask), and the UDP sockets on
# the port.
path() {
	ip link show nextgen-wg >/dev/null 2>&1
	echo "link $?"
	if command -v nft >/dev/null; then
		nft list table inet nextgen-path >/dev/null 2>&1
		echo "table $?"
	else
		echo "table nonft"
	fi
	echo "udp $(ss -Huan "sport = :51820" | grep -c .)"
}
# frozen: one line per volume the node mounts: its folder and "written" when a file written to it,
# removed and synced ended within 10 s, else "frozen". A write to a frozen filesystem waits for
# its thaw, so the write runs in the background and is waited for.
frozen() {
	local m n
	for m in /var/lib/nextgen/agent/volumes/*; do
		mountpoint -q "$m" || continue
		n=$(basename "$m")
		rm -f "/run/rehearsal-w-$n"
		( : >"$m/.rehearsal-write" && rm -f "$m/.rehearsal-write" && sync -f "$m" && : >"/run/rehearsal-w-$n" ) >/dev/null 2>&1 &
		for _ in $(seq 100); do [ -e "/run/rehearsal-w-$n" ] && break; sleep 0.1; done
		if [ -e "/run/rehearsal-w-$n" ]; then echo "$n written"; else echo "$n frozen"; fi
		rm -f "/run/rehearsal-w-$n"
	done
}
# recs: the stand'"'"'s two volumes'"'"' backup records: name, newest_at, newest_set, run ("-" for none).
recs() {
	local v f x
	for v in pg-data pg-dumps; do
		printf "%s" "$v"
		for f in newest_at newest_set run; do x=$(nx get volume_backup $v --tenant home --field $f | tr -d "\""); printf " %s" "${x:--}"; done
		echo
	done
}
# vals [--at INDEX]: each volume of the stand'"'"'s tenant this script reads: backup_every, backup_keep.
vals() {
	local v
	for v in pg-data pg-dumps rehearsal-idle; do
		echo "$v $(nx get volume $v --tenant home "$@" --field backup_every) $(nx get volume $v --tenant home "$@" --field backup_keep)"
	done
}
# opened: each open diagnosis in the tenants root and home, its code and object.
opened() {
	local t
	for t in root home; do nx problems --tenant $t | sed -n "s/, open since .*//p"; done | sort
}
'
root() { on 'sudo -n bash -s' <<<"$HELP$1"; }
stand() { # stand TREE ARGS: home-stand.sh from TREE, with the machine and folder checked first
	local tree=$1
	shift
	[ "$TRIAL_SSH" = "$HOST" ] && [ "$HOME_STAND_DIR" = "$LD" ] || die "TRIAL_SSH or HOME_STAND_DIR is not this run's"
	[ -z "$TRIAL" ] || [ "$TRIAL_SSH" != "$TRIAL" ] || die "refusing: TRIAL_SSH is the standing install's"
	bash "$tree/scripts/home-stand.sh" "$@"
}
export TRIAL_SSH="$HOST" HOME_STAND_DIR="$LD" HOME_STAND_VG="$VG"
hide() {
	local a
	a=$(sed -n 's/^ADDR=//p' "$LD/stand.env" 2>/dev/null)
	if [ -n "$a" ]; then sed "s/$(printf '%s' "$a" | sed 's/\./\\./g')/ADDRESS/g"; else cat; fi
}
# refusal SINCE: the server's first refusal of its store since SINCE, word for word, or nothing.
refusal() {
	root "journalctl -u nextgen-server --since '$1' --no-pager -o cat | grep -m1 'refusing to start'" 2>/dev/null | hide
}
# stop WHY: the stop the brief asks for: the output, the journals, the machine left as it is.
stop() {
	say "FAIL $*"
	root 'systemctl stop rehearsal-stopper 2>/dev/null; rm -f /var/tmp/rehearsal-stopper.sh' >/dev/null 2>&1
	[ -z "${SINCE:-}" ] || { r=$(refusal "$SINCE") && [ -n "$r" ] && say "FAIL the server refused its store since the raise: $r"; }
	say "-- the server's journal, last 40 lines:"
	root 'journalctl -u nextgen-server -n 40 --no-pager -o short-iso' 2>&1 | hide | sed 's/^/   /'
	say "-- the agent's journal, last 40 lines:"
	root 'journalctl -u nextgen-agent -n 40 --no-pager -o short-iso' 2>&1 | hide | sed 's/^/   /'
	say "STOPPED: the machine is left as it is for a person to look at; outputs in $W."
	say "To clean it afterwards: TRIAL_SSH=HOST HOME_STAND_DIR=$LD scripts/home-stand.sh down --yes --volumes, then on the machine as root: $UNDO"
	exit 1
}
# What this script adds beside the stand, taken away after down: the target, the old agent kept
# beside, and its drop-in.
DROPIN=/etc/systemd/system/nextgen-agent.service.d/rehearsal-old-agent.conf
UNDO="systemctl disable --now rehearsal-target 2>/dev/null; rm -f /etc/systemd/system/rehearsal-target.service $DROPIN; rmdir $(dirname "$DROPIN") 2>/dev/null; systemctl daemon-reload; rm -rf /var/tmp/rehearsal-target /var/tmp/rehearsal-agent-old"
# The backup target: restic's REST server, at its pinned release (as scripts/backup-node.sh).
RS_VER=0.15.0
RS_SHA_amd64=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007
RS_SHA_arm64=1ed250ee1cc6229ca0d22085616292233d9714d4820bf5e4c37e1b29fc4de8ea
RS_PORT=18443

# ---- clean at the start ------------------------------------------------------------------
CLEAN='[ -e /etc/nextgen/live ] && echo "live /etc/nextgen/live"
for p in /etc/nextgen /var/lib/nextgen /var/lib/nextgen-stand /var/lib/nextgen-raise /usr/local/bin/nextgen /var/tmp/rehearsal-backup /var/tmp/rehearsal-drill /var/tmp/rehearsal-stopper.sh /var/tmp/rehearsal-target /var/tmp/rehearsal-agent-old /etc/systemd/system/rehearsal-target.service /etc/systemd/system/nextgen-server.service.d /etc/systemd/system/nextgen-agent.service.d; do [ -e "$p" ] && echo "path $p"; done
ls -d /var/lib/nextgen.old-* /etc/nextgen.old-* /var/lib/nextgen-raise.done-* 2>/dev/null | sed "s/^/path /"
systemctl list-unit-files --no-legend "nextgen-*" "ng-testbed-*" 2>/dev/null | awk "{ print \"unit \" \$1 }"
lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d " " | grep -E "^(ngv|ngsnap)-" | sed "s/^/volume /"
true'
pre=$(root 'command -v runsc >/dev/null || echo "missing runsc (scripts/stage4-vm.sh install)"
vgs "$VG" >/dev/null 2>&1 || echo "missing the volume group $VG"
for c in restic curl openssl python3; do command -v $c >/dev/null || echo "missing $c"; done
'"$CLEAN") || die "the machine does not answer over REHEARSAL_SSH, or sudo -n is refused"
case $pre in *"live /etc/nextgen/live"*) die "refusing: /etc/nextgen/live marks the machine live" ;; esac
[ -z "$pre" ] || die "the machine is not clean or not ready: $(printf '%s' "$pre" | tr '\n' ';')"
say "the machine is clean: no live marker, no nextgen path, unit or logical volume; runsc and the volume group $VG are there"

FAILS=0
res() { # COND; res $? ID WHAT: a PASS or FAIL line from the condition's status, taken
	# before WHAT's own command substitutions change $?
	if [ "$1" = 0 ]; then say "PASS $2 $3"; else say "FAIL $2 $3"; FAILS=$((FAILS + 1)); fi
}
count() { cat "$LD/last-count" 2>/dev/null; }
cv() { root 'nx status --field cluster_version'; }
gen() { local g=${1##*-}; [ -n "$g" ] && [ "$g" != "$1" ] && printf '%d' "$((10#$g))"; }
# readings PART CMP BEFORE AFTER: the five readings of plans/release-12.md, "What the standing
# install needs", each a line of its own. CMP is compare's output from BEFORE to AFTER. At H.2
# the fourth asks that every instance kept its execution and start; at H.3, after a reboot that
# no sandbox outlives, that each was started again once, at the next generation, for the node's
# restart.
readings() {
	local p=$1 cmp=$2 before=$3 after=$4 r ln tb ud ur n k bad w e0 e1
	r=$(root path)
	ln=$(awk '$1 == "link" { print $2 }' <<<"$r") tb=$(awk '$1 == "table" { print $2 }' <<<"$r") ud=$(awk '$1 == "udp" { print $2 }' <<<"$r")
	[ -n "$ln" ] && [ "$ln" != 0 ]
	res $? "$p" "reading 1: ip link show nextgen-wg fails (exit ${ln:-?}): the machine has no device nextgen-wg"
	[ -n "$tb" ] && [ "$tb" != 0 ] && [ "$tb" != nonft ]
	res $? "$p" "reading 2: nft list table inet nextgen-path fails (exit ${tb:-?}): the machine has no table nextgen-path"
	[ "$ud" = 0 ]
	res $? "$p" "reading 3: no UDP socket on port 51820 (ss -uan lists ${ud:-?})"
	n=$(grep -c . "$before")
	if [ "$p" = H.2 ]; then
		k=$(grep -c ': kept execution' "$cmp")
		bad=$(grep 'started again' "$cmp" | sed 's/^ *//' | tr '\n' ';')
		[ "$k" = "$n" ] && [ -z "$bad" ]
		res $? "$p" "reading 4: every instance kept its execution and start through the raise: $k of $n kept${bad:+; started again: $bad}"
	else
		k=0 bad=""
		while read -r w e0 _; do
			e1=$(awk -v w="$w" '$1 == w { print $2 }' "$after")
			if grep -q "^   $w: started again: .*node .* restarted" "$cmp" && [ -n "$(gen "$e0")" ] && [ "$(gen "$e1")" = "$(($(gen "$e0") + 1))" ]; then
				k=$((k + 1))
			else
				bad="$bad $w"
			fi
		done <"$before"
		[ "$k" = "$n" ]
		res $? "$p" "reading 4: no sandbox outlives a reboot: each instance was started again once, at the next generation, for the node's restart: $k of $n${bad:+; not so:$bad}"
	fi
	ur=$(root 'nx status --field undeclared_reads')
	[ "$ur" = 0 ]
	res $? "$p" "reading 5: status reads undeclared_reads ${ur:-?}"
}
# nofreeze PART: no volume the node mounts is frozen. The stand mounts two, pg-data and pg-dumps.
nofreeze() {
	local r n f
	r=$(root frozen)
	n=$(grep -c ' written$' <<<"$r") f=$(awk '$2 == "frozen" { printf " %s", $1 }' <<<"$r")
	[ "$n" -ge 2 ] && [ -z "$f" ]
	res $? "$1" "no volume is frozen: a write to each of the $n volumes the node mounts ended within 10 s${f:+; a write did not end, so frozen:$f}"
}
# r0601 PART: no R0601 is open, and the diagnosis history holds none.
r0601() {
	local o h
	o=$(root opened | grep '^R0601 ')
	h=$(root 'nx decisions --from 1.0 --kind diagnosis' | grep -c 'R0601')
	[ -z "$o" ] && [ "$h" = 0 ]
	res $? "$1" "no R0601 is open${o:+ (open: $o)}, and the diagnosis history holds $h decisions that name R0601: the sign-in controller read the test provider at every start"
}
# decs ID SINCE: controller:backups's decisions about the volume ID since the index SINCE.
decs() { root "nx decisions --from $2 --target $1 --controller controller:backups"; }

# ---- H.1 the stand at the old release ----------------------------------------------------
say "== H.1 home-stand.sh up from release $RO"
stand "$OLD" up >"$W/up-old.out" 2>&1 || { hide <"$W/up-old.out" | tail -20; die "H.1 up from release $RO"; }
hide <"$W/up-old.out" | sed 's/^/   /'
stand "$OLD" check --wait 300 >"$W/check1.out" 2>&1 || { hide <"$W/check1.out"; die "H.1 check"; }
C1=$(count)
# H.1d: one more workload in the stand's tenant, its image declared by an index digest, as the
# standing install's household apps are; release 9's agent pulls it and fills its cache.
say "-- H.1d the workload digest, image $DREF, applied under release $RO"
printf '{"changes":[{"op":"put","kind":"workload","name":"digest","fields":{"image":"%s","user":"1000","lifecycle":"service","env":{},"stop_grace":"2s","command":["sleep","1000000000"]}},{"op":"put","kind":"volume","name":"rehearsal-idle","fields":{"class":"pinned","size":"64Mi"}}]}\n' "$DREF" |
	on 'sudo -n tee /var/tmp/rehearsal-digest.json >/dev/null' || die "H.1d copying the declaration"
root 'nx apply -f /var/tmp/rehearsal-digest.json --tenant home >/var/tmp/rehearsal-digest.out; rc=$?; tail -1 /var/tmp/rehearsal-digest.out; rm -f /var/tmp/rehearsal-digest.json /var/tmp/rehearsal-digest.out; exit $rc' 2>&1 | sed 's/^/   /'
[ "${PIPESTATUS[0]}" = 0 ] || die "H.1d applying the workload digest under release $RO"
i=0
until root inst >"$W/inst1" && grep -q '^digest .* running$' "$W/inst1"; do
	i=$((i + 1))
	if [ $i -gt 60 ]; then
		root 'nx view workload digest --tenant home; journalctl -u nextgen-agent --no-pager -o cat | grep -E "busybox|digest|image" | tail -20' 2>&1 | hide | sed 's/^/   /'
		die "H.1d release $RO does not run a workload declared by an index digest within 300 s (above: its view and the agent's lines); the machine is left as it is"
	fi
	sleep 5
done
DEID=$(awk '$1 == "digest" { print $2 }' "$W/inst1")
root "journalctl -u nextgen-agent --no-pager -o cat | grep -E 'busybox@|$DIGEST_HEX|$DEID'" 2>&1 | hide | sed 's/^/   release '"$RO"' agent: /'
icache=$(root "find /var/lib/nextgen/images -name '$DIGEST_HEX' 2>/dev/null | head -1")
V1=$(cv)
sed 's/^/   /' "$W/inst1"
[ "$V1" = "$RO" ] || die "H.1 the cluster version is $V1, not $RO"
awk '$5 != "running" { exit 1 }' "$W/inst1" || die "H.1 an instance does not run"
say "PASS H.1 release $RO's stand is up and its check passes: count $C1, cluster version $V1, 5 of 5 instances running"
r0601 H.1
say "PASS H.1d release $RO runs the workload digest, declared by index digest, as execution $DEID; release $RO's image cache $([ -n "$icache" ] && echo holds || echo does not hold) the index blob"

# ---- H.1b a backup target, and a first backup of each volume under the old release ---------
say "== H.1b a backup target on the machine's loopback, declared under release $RO"
root 'set -e
T=/var/tmp/rehearsal-target
case $(uname -m) in x86_64) A=amd64 S='"$RS_SHA_amd64"' ;; aarch64) A=arm64 S='"$RS_SHA_arm64"' ;; *) echo "no rest-server for $(uname -m)"; exit 1 ;; esac
mkdir -p -m 700 $T $T/data
curl -fsSL -o $T/rs.tgz "https://github.com/restic/rest-server/releases/download/v'"$RS_VER"'/rest-server_'"$RS_VER"'_linux_$A.tar.gz"
[ "$(sha256sum $T/rs.tgz | cut -d" " -f1)" = "$S" ] || { echo "rest-server'"'"'s tarball does not have the pinned SHA-256"; exit 1; }
tar -xzf $T/rs.tgz -C $T && install -m 755 $T/rest-server_'"$RS_VER"'_linux_$A/rest-server $T/rest-server && rm -rf $T/rs.tgz $T/rest-server_*
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=rehearsal-target -addext subjectAltName=IP:127.0.0.1 -keyout $T/rs.key -out $T/rs.crt >/dev/null 2>&1
U=rehearsal P=$(head -c 18 /dev/urandom | base64 | tr -d "/+=")
printf "%s:{SHA}%s\n" $U "$(printf %s "$P" | openssl dgst -binary -sha1 | base64)" >$T/htpasswd
printf "[Unit]\nDescription=the raise rehearsal'"'"'s backup target\n[Service]\nExecStart=$T/rest-server --listen 127.0.0.1:'"$RS_PORT"' --path $T/data --append-only --private-repos --htpasswd-file $T/htpasswd --tls --tls-cert $T/rs.crt --tls-key $T/rs.key\n[Install]\nWantedBy=multi-user.target\n" >/etc/systemd/system/rehearsal-target.service
systemctl daemon-reload && systemctl enable --now -q rehearsal-target
(umask 077; printf %s $U >$T/u; printf %s "$P" >$T/p)
nx secret set backup-target "username=@$T/u" "password=@$T/p" --tenant root >$T/out || { rm -f $T/u $T/p; cat $T/out; exit 1; }
tail -1 $T/out; rm -f $T/u $T/p $T/out
python3 -I -c "import json, sys; print(json.dumps({\"changes\": [{\"op\": \"put\", \"kind\": \"backup_target\", \"name\": \"default\", \"fields\": {\"address\": sys.argv[1], \"credential\": \"backup-target\", \"ca\": open(sys.argv[2]).read()}}]}))" https://127.0.0.1:'"$RS_PORT"'/$U $T/rs.crt >$T/target.json
nx apply -f $T/target.json --tenant root >$T/out || { cat $T/out; exit 1; }
tail -1 $T/out; rm -f $T/target.json $T/out' 2>&1 | sed 's/^/   /'
[ "${PIPESTATUS[0]}" = 0 ] || die "H.1b the backup target under release $RO"
i=0
until root recs >"$W/recs1" && [ "$(awk '$2 ~ /^[0-9][0-9][0-9][0-9]-/' "$W/recs1" | grep -c .)" = 2 ]; do
	i=$((i + 1))
	[ $i -gt 60 ] && { cat "$W/recs1"; root 'journalctl -u nextgen-agent --no-pager -o cat | grep -i backup | tail -10' | hide; die "H.1b release $RO did not back up pg-data and pg-dumps within 300 s of the target"; }
	sleep 5
done
say "PASS H.1b release $RO backed up the stand's two volumes to a target on the machine's loopback: $(awk '{ printf "%s at %s; ", $1, $2 }' "$W/recs1")"
VALS1=$(root vals)
say "-- under release $RO, each volume's backup_every (ms) and backup_keep: $(tr '\n' ';' <<<"$VALS1")"

# ---- H.1s the store's backup, just before the raise --------------------------------------
say "== H.1s the store's own backup under release $RO, just before the raise"
root 'key=$(sed -n "s/^NEXTGEN_SECRET_KEY=//p" /etc/nextgen/server.env | tail -1); key=${key:-/etc/nextgen/secrets.key}
B=/var/tmp/rehearsal-backup
mkdir -m 700 "$B" && /usr/local/lib/nextgen/backup.sh --target "$B" --secret-key "$key" >/var/tmp/rehearsal-backup.out 2>&1
rc=$?
tail -1 /var/tmp/rehearsal-backup.out
rm -rf "$B" /var/tmp/rehearsal-backup.out
newest=$(ls /var/lib/nextgen/server/snap/ 2>/dev/null | sed -n "s/^\([0-9a-f]*\)\.snap$/\1/p" | sort | tail -1)
echo "snapshot $(nx status --field snapshot) applied $(nx status --field applied) newest $((16#${newest:-0}))"
exit $rc' >"$W/backup1.out" 2>&1 || { hide <"$W/backup1.out" | sed 's/^/   /'; die "H.1s the store's backup under release $RO"; }
hide <"$W/backup1.out" | sed 's/^/   /'
read -r _ S1 _ A1 _ N1 < <(grep '^snapshot ' "$W/backup1.out")
[ -n "${S1:-}" ] && [ "$S1" -gt 0 ] 2>/dev/null && [ "$S1" = "$N1" ] && [ "$S1" -le "$A1" ] ||
	die "H.1s the store's backup left no log snapshot of release $RO as the newest: $(grep '^snapshot ' "$W/backup1.out")"
say "PASS H.1s the store's backup ran under release $RO just before the raise: its log snapshot at index $S1 is the newest on disk (the applied index was $A1)"

# ---- H.2 the raise -----------------------------------------------------------------------
say "== H.2 home-stand.sh up from this tree, release $RN, on the same machine"
OPEN1=$(root opened)
say "-- open before the raise: $( [ -n "$OPEN1" ] && tr '\n' ';' <<<"$OPEN1" || echo "no diagnosis")"
# The agent held at release $RO through the raise, as the standing install takes the control
# plane first and its agent after: release $RO's binary kept beside, and a drop-in of this
# script's that starts it with this tree's unit's flags. install's daemon-reload reads it, and
# its restart of the agent starts release $RO's. H.2a takes it away.
AEXEC=$(sed -n 's|^ExecStart=/usr/local/bin/nextgen agent |ExecStart=/var/tmp/rehearsal-agent-old agent |p' "$ROOT/scripts/home-trial/nextgen-agent.service")
[ -n "$AEXEC" ] || die "H.2 this tree's agent unit has no ExecStart of /usr/local/bin/nextgen agent"
printf '[Service]\nExecStart=\n%s\n' "$AEXEC" | on "sudo -n install -m 755 /usr/local/bin/nextgen /var/tmp/rehearsal-agent-old && sudo -n install -d -m 755 $(dirname "$DROPIN") && sudo -n tee $DROPIN >/dev/null" ||
	die "H.2 keeping release $RO's agent beside"
SINCE=$(root 'date -u "+%Y-%m-%d %H:%M:%S"')
# H.2s: the watcher that stops the server straight after its first start under release $RN.
# journalctl runs as a coprocess, so it is ended as soon as the finalize line is read.
on 'sudo -n tee /var/tmp/rehearsal-stopper.sh >/dev/null' <<'STOPPER' || die "H.2s copying the watcher"
set -u
coproc J { exec journalctl -u nextgen-server -f -n 0 -o cat; }
while IFS= read -r l <&"${J[0]}"; do
	case $l in "finalize written at index"*) break ;; esac
done
kill "$J_PID" 2>/dev/null
# The first start's environment, read while it runs, before the stop below: the stand's test
# settings, by which the sign-in controller reads the test provider, are there or not.
pid=$(systemctl show -p MainPID --value nextgen-server)
lb=$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | grep -c '^NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1$')
# start joins the start under way and returns when systemd says it started, as install.sh's
# restart did; the restart then follows at once.
systemctl start nextgen-server
systemctl restart nextgen-server
echo "restarted, rc $?"
echo "first start: loopback $lb"
STOPPER
root 'systemd-run --unit=rehearsal-stopper --collect --quiet --property=RuntimeMaxSec=1800 bash /var/tmp/rehearsal-stopper.sh' || die "H.2s starting the watcher"
stand "$ROOT" up >"$W/up-new.out" 2>&1
rc=$?
hide <"$W/up-new.out" | sed 's/^/   /'
[ "$rc" = 0 ] || stop "H.2 up from release $RN (exit $rc)"
# This boot only: the journal keeps an earlier run's watcher, on a machine run twice.
root 'journalctl -b -u rehearsal-stopper --no-pager -o cat | grep -E "^(restarted|first start)"; systemctl stop rehearsal-stopper 2>/dev/null; rm -f /var/tmp/rehearsal-stopper.sh' >"$W/stopper.out" 2>&1
say "-- the watcher: $(tr '\n' ';' <"$W/stopper.out")"
say "-- what up printed about the store:"
grep -E 'store|raise|raised' "$W/up-new.out" | hide | sed 's/^/   /'
root "journalctl -u nextgen-server --since '$SINCE' --no-pager -o cat" >"$W/server-h2.log" 2>&1
awk '/brings this store forward|refuses this store/ { p = 1 } p { print } /^finalize written/ { p = 0 }' "$W/server-h2.log" >"$W/plan"
say "-- the server's plan at its first start under release $RN:"
sed 's/^/   /' "$W/plan"
grep -q "^release $RN brings this store forward from cluster version $RO" "$W/plan" && grep -q "^finalize written at index .*: cluster version $RN" "$W/plan" ||
	stop "H.2 the server did not bring the store forward in one finalize entry (its log: $W/server-h2.log)"
nfin=$(grep -c '^finalize written' "$W/server-h2.log")
stand "$ROOT" check --wait 300 >"$W/check2.out" 2>&1 || { hide <"$W/check2.out"; stop "H.2 check after the raise"; }
hide <"$W/check2.out" | sed 's/^/   /'
C2=$(count)
root inst >"$W/inst2"
V2=$(cv)
awk '$5 != "running" { exit 1 }' "$W/inst2" || { cat "$W/inst2"; stop "H.2 an instance does not run after the raise"; }
# kept: the same execution and start as before; else started again, with the decision's reason.
compare() { # compare BEFORE AFTER: one line per workload
	local w e0 p0 c0 e1 p1 c1 why
	while read -r w e0 p0 c0 _; do
		read -r _ e1 p1 c1 _ < <(grep "^$w " "$2")
		if [ "$e0" = "$e1" ] && [ "$p0" = "$p1" ] && [ "$c0" = "$c1" ]; then
			say "   $w: kept execution $e1, sandbox pid $p1, created $c1"
		else
			why=$(root "nx decisions --from 1.0 --tenant home --workload $w --controller controller:instances" | tail -1 | sed 's/ \[.*//')
			say "   $w: started again: $e0 at $c0 -> $e1 at $c1 (the last decision: ${why:-?})"
		fi
	done <"$1"
}
say "-- the instances, before and after the raise:"
compare "$W/inst1" "$W/inst2" | tee "$W/cmp2"
ctl=$(root 'nx controllers --order' | grep -c '^controller:')
ur=$(root 'nx status --field undeclared_reads')
[ "$nfin" = 1 ] && [ -n "$C2" ] && [ "$C2" -gt "$C1" ]
res $? H.2 "up from release $RN brought the store forward in $nfin finalize entry, and check passes with the count gone on: $C1 -> $C2"
[ "$V2" = "$RN" ] && [ "$ctl" = 10 ] && [ "$ur" = 0 ]
res $? H.2 "the cluster version is $RN (got $V2); controllers lists $ctl; undeclared reads $ur; every instance runs ($(grep -c 'kept' "$W/cmp2") kept, $(grep -c 'started again' "$W/cmp2") started again)"
# H.2s, again: the server restarted, then restarted again as soon as that restart returns, which
# is when systemd says it started, five times; a restart that fails ends the tries. Ten starts
# in a few seconds pass systemd's start limit (five in 10 s), which refuses a start with no word
# from the server: reset-failed clears that count before each try, and does nothing else.
root 'exec 2>&1; for i in 1 2 3 4 5; do systemctl reset-failed nextgen-server; systemctl restart nextgen-server || { echo "try $i: the first restart failed"; exit 1; }; systemctl restart nextgen-server || { echo "try $i: the second restart failed"; exit 1; }; done; echo "five tries"' >"$W/twice.out" 2>&1
say "-- restarted twice in a row: $(tail -1 "$W/twice.out")"
# H.2s: from the first start under release $RN on. systemd's lines carry the unit's name; the
# server's own lines are read after the finalize line.
root "journalctl -u nextgen-server --since '$SINCE' --no-pager -o short-unix" >"$W/server-h2u.log" 2>&1
read -r gap after < <(awk '/finalize written at index/ { f = 1 }
	f && !t1 && /Started nextgen-server.service/ { t1 = $1 }
	t1 && !t2 && /Stopping nextgen-server.service/ { t2 = $1 }
	t2 && ls == "" && /: last stop: / { ls = $0; sub(/.*: last stop: /, "", ls) }
	END { g = -1; if (t1 && t2) g = (t2 - t1) * 1000; if (ls == "") ls = "-"; printf "%d %s\n", g, ls }' "$W/server-h2u.log")
awk '/finalize written at index/ { f = 1 } f && /: last stop: / { n++ } END { print n + 0 }' "$W/server-h2u.log" >"$W/h2s.n"
awk '/finalize written at index/ { f = 1 } f && /: last stop: / && !/: last stop: clean$/ { sub(/.*: last stop: /, ""); print }' "$W/server-h2u.log" >"$W/h2s.unclean"
ref=$(grep -m1 'refusing to start' "$W/server-h2u.log" | sed 's/.*nextgen server: //' | hide)
dirty=$(grep -m1 'did not stop cleanly' "$W/server-h2u.log" | sed 's/.*nextgen server: //' | hide)
grep -q '^restarted, rc 0' "$W/stopper.out" && [ "$gap" -ge 0 ] && [ "$gap" -lt 100 ] && [ "$after" = clean ]
res $? H.2s "the server was stopped $gap ms after its first start under release $RN (systemd's Started to its Stopping), and its next start read \"last stop: $after\""
[ -z "$ref" ] && [ -z "$dirty" ] && [ ! -s "$W/h2s.unclean" ] && grep -q "^five tries" "$W/twice.out"
res $? H.2s "after five more restarts each straight after a start, since the raise no start refused the store${ref:+ (it did: $ref)}, no stop said the store did not stop cleanly${dirty:+ (one did: $dirty)}, and the $(cat "$W/h2s.n") starts after the first under release $RN read \"last stop: clean\"$([ -s "$W/h2s.unclean" ] && printf '; not so: %s' "$(tr '\n' ';' <"$W/h2s.unclean")")$(grep -q '^five tries' "$W/twice.out" || printf '; the restarts: %s' "$(tail -1 "$W/twice.out")")"
say "-- read once: wireguard-tools on the machine, and the agent's lines about the path since the raise, word for word:"
root 'if dpkg -s wireguard-tools >/dev/null 2>&1; then echo "wireguard-tools is installed; wg is $(command -v wg || echo "not on the PATH")"; else echo "wireguard-tools is not installed; wg is $(command -v wg || echo "not on the PATH")"; fi' 2>&1 | sed 's/^/   /'
root "journalctl -u nextgen-agent --since '$SINCE' --no-pager -o cat" >"$W/agent-h2.log" 2>&1
grep -E '(^|[^a-z])path: ' "$W/agent-h2.log" | hide | sed 's/^/   agent: /'
grep -qE '(^|[^a-z])path: ' "$W/agent-h2.log" || say "   agent: no line about the path since the raise"
say "-- the five readings after the raise, before the reboot:"
readings H.2 "$W/cmp2" "$W/inst1" "$W/inst2"
# The plan, from 12 to 13 only: what plans/release-13.md says the raise prints, in the 16 lines
# "Build log: D" counts from the first line to the last.
if [ "$RO" = 12 ] && [ "$RN" = 13 ]; then
	awk '/^release 13 brings this store forward/ { p = 1 } p { print } p && /cluster version 12 -> 13$/ { exit }' "$W/plan" >"$W/plan13"
	nl=$(grep -c . "$W/plan13")
	ctls=$(sed -n 's/^ *~ controller \([a-z-]*\):.*/\1/p' "$W/plan13" | sort | tr '\n' ' ')
	grep -qF '~ backup_every (field 5): its default changes from 24h to 1h; objects keep their values' "$W/plan13" &&
		grep -qF '~ backup_keep (field 6): its default changes from 14 to 336; objects keep their values' "$W/plan13" &&
		grep -qF '+ newest_set (field 14)' "$W/plan13" && grep -qF '+ diagnosis R0119' "$W/plan13" &&
		grep -qF '~ diagnosis R0113: reworded' "$W/plan13" && [ "$ctls" = "backups diagnoses " ] &&
		! grep -qE '^ *\+ (kind|controller) ' "$W/plan13" && [ "$nl" = 16 ] && tail -1 "$W/plan13" | grep -q 'cluster version 12 -> 13$'
	res $? H.2 "the server's plan from 12 to 13: backup_every 24h to 1h and backup_keep 14 to 336, each with \"objects keep their values\"; + newest_set; + R0119; R0113 reworded; the declarations of controllers changed: ${ctls:-none}; no kind or controller added; $nl lines (16 wanted)"
fi
# Every volume keeps its values at the finalize entry; up's own apply of the stand's declarations
# comes after it.
FIN=$(sed -n 's/^finalize written at index \([0-9.]*\):.*/\1/p' "$W/plan" | head -1)
VALSF=$(root "vals --at $FIN") VALS2=$(root vals)
[ -n "$FIN" ] && [ "$VALSF" = "$VALS1" ] && [ "$(grep '^rehearsal-idle ' <<<"$VALS2")" = "$(grep '^rehearsal-idle ' <<<"$VALS1")" ]
res $? H.2 "every volume reads at the finalize entry's index ${FIN:-?} the backup_every and backup_keep it read under release $RO ($(tr '\n' ';' <<<"$VALSF")), and rehearsal-idle, which up does not declare again, reads them after up too ($(grep '^rehearsal-idle ' <<<"$VALS2"))"
say "-- after up, which applied examples/postgres/postgres.json again with no period: $(grep -v '^rehearsal-idle ' <<<"$VALS2" | tr '\n' ';')"
# The stand's order: its test settings are in place at the first start under release $RN, so no
# start ever runs without them. Without them a start is harmless only until the sign-in
# controller's next read of the provider, one check period (10 min) after its last, which a
# short rehearsal does not reach: so the environment of that start is read, by the watcher.
lb=$(sed -n 's/^first start: loopback //p' "$W/stopper.out")
[ "$lb" = 1 ]
res $? H.2 "the first start under release $RN had the stand's test settings in its environment (NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1: ${lb:-not read}), so no start ran without them"
OPEN2=$(root opened)
new=$(comm -13 <(printf '%s\n' "$OPEN1") <(printf '%s\n' "$OPEN2") | grep . | tr '\n' ';')
[ -z "$new" ]
res $? H.2 "no diagnosis is open after the raise that was not open before it ($(grep -c . <<<"$OPEN1") before, $(grep -c . <<<"$OPEN2") after${new:+; new: $new})"
r0601 H.2
APID=$(root 'systemctl show -p MainPID --value nextgen-agent')
AEXE=$(root "readlink /proc/$APID/exe") PROTO_OLD=$(root 'nx node node-1 --field protocol')
[ "$AEXE" = /var/tmp/rehearsal-agent-old ]
res $? H.2 "the agent is still release $RO's through the raise: its process runs ${AEXE:-?}, and its session is at protocol ${PROTO_OLD:-?}"
nofreeze H.2

# ---- H.2k the server killed while the old release's snapshot is the newest ----------------
say "== H.2k the server killed with SIGKILL while release $RO's log snapshot at $S1 is the newest"
SN=$(root 'nx status --field snapshot')
if [ "$SN" != "$S1" ]; then
	res 1 H.2k "the newest log snapshot is at ${SN:-?}, not release $RO's at $S1: the case was not run"
else
	SINCEK=$(root 'date -u "+%Y-%m-%d %H:%M:%S"')
	sleep 1
	root 'kill -KILL "$(systemctl show -p MainPID --value nextgen-server)"' || stop "H.2k the kill"
	sleep 3
	i=0
	# A refused start keeps the unit starting for up to 60 s (its ExecStartPost), and systemd
	# starts it again after that: up to 150 s is waited for, so a refusal is seen and said.
	until root 'nx status --field applied' 2>/dev/null | grep -qx '[0-9][0-9]*'; do
		i=$((i + 1))
		[ $i -gt 75 ] && break
		sleep 2
	done
	root "journalctl -u nextgen-server --since '$SINCEK' --no-pager -o cat" >"$W/server-h2k.log" 2>&1
	say "-- the server's lines about its start after the kill, word for word:"
	grep -E 'rebuilding|log snapshot at|last stop|rebuilt from snapshot|refusing to start' "$W/server-h2k.log" | hide | sed 's/^/   /'
	refk=$(grep -m1 'refusing to start' "$W/server-h2k.log" | sed 's/^nextgen server: //' | hide)
	stand "$ROOT" check --wait 300 >"$W/check2k.out" 2>&1
	ck=$?
	C2K=$(count)
	root inst >"$W/inst2k"
	compare "$W/inst2" "$W/inst2k" >"$W/cmp2k"
	[ -z "$refk" ] && [ "$ck" = 0 ] && grep -q '^last stop: not clean' "$W/server-h2k.log" &&
		grep -q "^rebuilt from snapshot $S1, and entries" "$W/server-h2k.log" &&
		[ -n "$C2K" ] && [ "$C2K" -gt "$C2" ] && [ "$(grep -c ': kept execution' "$W/cmp2k")" = "$(grep -c . "$W/inst2")" ]
	res $? H.2k "the server killed while release $RO's log snapshot at $S1 was the newest: its next start rebuilt from that snapshot and the log after it, the finalize entry included${refk:+, but a start refused: $refk}; check $([ "$ck" = 0 ] && echo passes || echo fails), the count goes on: $C2 -> ${C2K:-?}, $(grep -c ': kept execution' "$W/cmp2k") of $(grep -c . "$W/inst2") instances kept their execution and start"
	C2=${C2K:-$C2}
fi

# ---- H.2b a backup by the old agent, each volume alone -------------------------------------
say "== H.2b the stand's two volumes at a period of one minute, backed up by release $RO's agent"
python3 -I - "$ROOT/examples/postgres/postgres.json" >"$W/vols-1m.json" <<'PY' || die "H.2b writing the volumes' changeset"
import json, sys
ch = [c for c in json.load(open(sys.argv[1]))["changes"] if c["kind"] == "volume"]
for c in ch:
    c["fields"]["backup_every"] = "1m"
print(json.dumps({"changes": ch}))
PY
VID_DATA=$(root 'nx get volume pg-data --tenant home --field id') VID_DUMPS=$(root 'nx get volume pg-dumps --tenant home --field id')
root recs >"$W/recs2b0"
AB=$(root 'nx status --field applied')
on 'sudo -n tee /var/tmp/rehearsal-vols.json >/dev/null' <"$W/vols-1m.json" &&
	root 'nx apply -f /var/tmp/rehearsal-vols.json --tenant home | tail -1; rm -f /var/tmp/rehearsal-vols.json' | sed 's/^/   /'
# A new backup of each: newest_at moves from what it read before the put.
i=0
until root recs >"$W/recs2b" && [ "$(join "$W/recs2b0" "$W/recs2b" | awk '$2 != $5 && $5 ~ /^[0-9]/' | grep -c .)" = 2 ]; do
	i=$((i + 1))
	[ $i -gt 48 ] && { cat "$W/recs2b"; stop "H.2b no new backup of pg-data and pg-dumps within 240 s of a period of one minute"; }
	sleep 5
done
{ decs "$VID_DATA" "$AB"; decs "$VID_DUMPS" "$AB"; } >"$W/decs2b"
alone=$(grep -cF ' orders run ' "$W/decs2b") sets=$(grep -cF ' orders set run ' "$W/decs2b")
named=$(awk '$3 != "-"' "$W/recs2b" | grep -c .)
[ "$(decs "$VID_DATA" "$AB" | grep -cF ' orders run ')" -ge 1 ] && [ "$(decs "$VID_DUMPS" "$AB" | grep -cF ' orders run ')" -ge 1 ] && [ "$sets" = 0 ] && [ "$named" = 0 ]
res $? H.2b "release $RO's agent, at protocol $PROTO_OLD, backs up each volume alone, as before: $(awk '{ printf "%s at %s, set %s; ", $1, $2, $3 }' "$W/recs2b")$alone decisions \"orders run\", $sets \"orders set run\""

# ---- H.2a this tree's agent under this tree's unit -----------------------------------------
say "== H.2a the agent's drop-in taken away and the agent restarted: release $RN's agent under release $RN's unit"
# Between two runs, so that the restart does not end one.
i=0
until root recs >"$W/recs2a0" && [ "$(awk '$4 == "-"' "$W/recs2a0" | grep -c .)" = 2 ]; do
	i=$((i + 1)); [ $i -gt 60 ] && stop "H.2a a backup run is still in flight after 120 s"; sleep 2
done
AA=$(root 'nx status --field applied')
SINCEA=$(root 'date -u "+%Y-%m-%d %H:%M:%S"')
root "rm -f $DROPIN; rmdir $(dirname "$DROPIN") 2>/dev/null; systemctl daemon-reload && systemctl restart nextgen-agent" || stop "H.2a the agent's restart"
i=0
until root inst >"$W/inst2a" && awk '$5 != "running" { exit 1 }' "$W/inst2a" && [ "$(root 'nx node node-1 --field protocol')" != "$PROTO_OLD" ]; do
	i=$((i + 1)); [ $i -gt 60 ] && { cat "$W/inst2a"; stop "H.2a the instances or the new session not back within 300 s of the agent's restart"; }
	sleep 5
done
APID=$(root 'systemctl show -p MainPID --value nextgen-agent')
AEXE=$(root "readlink /proc/$APID/exe") PROTO_NEW=$(root 'nx node node-1 --field protocol')
thaw=$(root 'systemctl show -p ExecStopPost --value nextgen-agent' | grep -c 'fsfreeze -u')
compare "$W/inst2" "$W/inst2a" | tee "$W/cmp2a"
kept=$(grep -c ': kept execution' "$W/cmp2a")
[ "$AEXE" = /usr/local/bin/nextgen ] && [ "$thaw" = 1 ] && [ -n "$PROTO_NEW" ] && [ "$PROTO_NEW" -gt "$PROTO_OLD" ] && [ "$kept" = "$(grep -c . "$W/inst2")" ]
res $? H.2a "the agent restarted as release $RN's (${AEXE:-?}) under release $RN's unit, whose ExecStopPost thaws ($thaw line): its session at protocol ${PROTO_NEW:-?} (it was $PROTO_OLD), and every sandbox kept: $kept of $(grep -c . "$W/inst2") kept their execution and start"
i=0
until root recs >"$W/recs2a" && [ "$(awk '$3 != "-"' "$W/recs2a" | grep -c .)" = 2 ]; do
	i=$((i + 1))
	[ $i -gt 48 ] && { cat "$W/recs2a"; stop "H.2a no backup of pg-data and pg-dumps names a set within 240 s of the agent's restart"; }
	sleep 5
done
read -r _ at1 set1 _ < <(grep '^pg-data ' "$W/recs2a")
read -r _ at2 set2 _ < <(grep '^pg-dumps ' "$W/recs2a")
{ decs "$VID_DATA" "$AA"; decs "$VID_DUMPS" "$AA"; } >"$W/decs2a"
ord=$(grep -cF " orders set run ${set1: -8} " "$W/decs2a")
fz=$(root "journalctl -u nextgen-agent --since '$SINCEA' --no-pager -o cat" | grep -m1 "of set $set1: .* frozen for")
say "   agent: ${fz:-no line of the milliseconds frozen}"
[ "$set1" = "$set2" ] && [ "$at1" = "$at2" ] && [ "$ord" = 1 ]
res $? H.2a "release $RN's agent backs up the joined volumes as one set: pg-data and pg-dumps name set $set1 and $set2, at $at1 and $at2; $ord decision \"orders set run\""
nofreeze H.2a
root 'nx apply -f /var/lib/nextgen-stand/examples/postgres/postgres.json --tenant home | tail -1' | sed 's/^/   /'
VALS2A=$(root vals)
[ "$VALS2A" = "$VALS2" ]
res $? H.2a "examples/postgres/postgres.json applied again, as up applies it: every volume reads what it read after up ($(tr '\n' ';' <<<"$VALS2A"))"

# ---- H.3 a reboot ------------------------------------------------------------------------
say "== H.3 the machine rebooted; after it, reads only"
. "$LD/stand.env"
page() { curl -sS -m 2 --cacert "$LD/test-root.pem" --resolve "page.$ZONE:443:$ADDR" "https://page.$ZONE/" 2>/dev/null | grep -q hello; }
boot0=$(root 'cat /proc/sys/kernel/random/boot_id')
on 'sudo -n systemctl reboot' >/dev/null 2>&1
i=0
while page; do i=$((i + 1)); [ $i -gt 120 ] && stop "H.3 the page still answers 120 s after the reboot command"; sleep 1; done
i=0
until page; do i=$((i + 1)); [ $i -gt 600 ] && stop "H.3 the page does not answer within 600 s of the reboot"; sleep 1; done
TPAGE=$(date +%s)
i=0
until b=$(root 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null) && [ -n "$b" ]; do i=$((i + 1)); [ $i -gt 120 ] && stop "H.3 ssh does not answer"; sleep 2; done
[ "$b" != "$boot0" ] || stop "H.3 the machine did not reboot"
read -r vnow btime < <(root 'printf "%s %s\n" "$(date +%s)" "$(awk "/^btime/ { print \$2 }" /proc/stat)"')
lnow=$(date +%s)
SECS=$((TPAGE - (btime - (vnow - lnow))))
i=0
until root inst >"$W/inst3" && awk '$5 != "running" { exit 1 }' "$W/inst3"; do
	i=$((i + 1))
	[ $i -gt 120 ] && { cat "$W/inst3"; stop "H.3 an instance did not start within 600 s of ssh answering"; }
	sleep 5
done
stand "$ROOT" check --wait 600 >"$W/check3.out" 2>&1 || { hide <"$W/check3.out"; stop "H.3 check after the reboot"; }
hide <"$W/check3.out" | sed 's/^/   /'
C3=$(count)
sed 's/^/   /' "$W/inst3"
say "-- the agent's log about images since the boot:"
root 'journalctl -u nextgen-agent -b --no-pager -o cat' >"$W/agent-h3.log" 2>&1
grep -iE 'image|pull|cache' "$W/agent-h3.log" | hide | sed 's/^/   /' | tail -20
pulls=$(grep -c 'pulled it again' "$W/agent-h3.log")
say "-- H.3d the release $RN agent's lines about the image $DREF and the workload digest since the boot, word for word:"
DEID3=$(awk '$1 == "digest" { print $2 }' "$W/inst3")
grep -E "busybox@|$DIGEST_HEX|$DEID3" "$W/agent-h3.log" | hide | sed 's/^/   /' | tee "$W/digest-h3"
grep -qiE 'refus|could not' "$W/digest-h3" && stop "H.3d the release $RN agent refused the image declared by digest"
say "-- the agent's lines about the path since the boot, word for word:"
grep -E '(^|[^a-z])path: ' "$W/agent-h3.log" | hide | sed 's/^/   agent: /'
grep -qE '(^|[^a-z])path: ' "$W/agent-h3.log" || say "   agent: no line about the path since the boot"
say "-- the instances, before and after the reboot:"
compare "$W/inst2" "$W/inst3" | tee "$W/cmp3"
say "-- the five readings after the reboot:"
readings H.3 "$W/cmp3" "$W/inst2" "$W/inst3"
nofreeze H.3
dpull=$(grep -c 'pulled it again' "$W/digest-h3")
[ -n "$DEID3" ] && [ "$DEID3" != "$DEID" ] && grep -q '^digest .* running$' "$W/inst3"
res $? H.3d "after the reboot the workload digest runs again as $DEID3 (it was $DEID), from the cache release $RO's agent filled; pulled again: $dpull"
[ -n "$C3" ] && [ "$C3" -gt "$C2" ]
res $? H.3 "after the reboot every instance runs with no command but reads, check passes and the count goes on: $C2 -> $C3; the page answered $SECS s after the kernel's start; images pulled again: $pulls"

# ---- H.4 the agent restarted alone -------------------------------------------------------
say "== H.4 systemctl restart nextgen-agent"
root 'systemctl restart nextgen-agent' || stop "H.4 the restart"
i=0
until root inst >"$W/inst4" && awk '$5 != "running" { exit 1 }' "$W/inst4" && root 'nx view workload pg --tenant home --field ready' | grep -qx ready; do
	i=$((i + 1))
	[ $i -gt 60 ] && { cat "$W/inst4"; stop "H.4 an instance does not run within 300 s of the agent's restart"; }
	sleep 5
done
stand "$ROOT" check --wait 300 >"$W/check4.out" 2>&1 || { hide <"$W/check4.out"; stop "H.4 check after the agent's restart"; }
C4=$(count)
compare "$W/inst3" "$W/inst4" | tee "$W/cmp4"
[ -n "$C4" ] && [ "$C4" -gt "$C3" ]
res $? H.4 "after the agent's restart every instance runs ($(grep -c 'kept' "$W/cmp4") kept their execution and start, $(grep -c 'started again' "$W/cmp4") started again), check passes and the count goes on: $C3 -> $C4"
nofreeze H.4

# ---- H.5 the recovery drill --------------------------------------------------------------
say "== H.5 the recovery drill: backup.sh, then restore-drill.sh"
root 'key=$(sed -n "s/^NEXTGEN_SECRET_KEY=//p" /etc/nextgen/server.env | tail -1); key=${key:-/etc/nextgen/secrets.key}
B=/var/tmp/rehearsal-backup D=/var/tmp/rehearsal-drill
mkdir -m 700 "$B" && /usr/local/lib/nextgen/backup.sh --target "$B" --secret-key "$key" >/var/tmp/rehearsal-backup.out 2>&1 || { tail -5 /var/tmp/rehearsal-backup.out; exit 1; }
tail -2 /var/tmp/rehearsal-backup.out
bash /var/lib/nextgen-stand/scripts/home-trial/restore-drill.sh --from "$(ls -d "$B"/nextgen-* | tail -1)" --into "$D" --secret-key "$key" --node-kept node-1
rc=$?
rm -rf "$B" "$D" /var/tmp/rehearsal-backup.out
exit $rc' >"$W/drill.out" 2>&1
rc=$?
sed 's/^/   /' "$W/drill.out" | tail -25
[ "$rc" = 0 ]
res $? H.5 "the recovery drill: backup.sh, then restore-drill.sh on it, rc $rc"

# ---- clean -------------------------------------------------------------------------------
if [ "$FAILS" != 0 ]; then
	say "FAIL raise-rehearsal: $FAILS failed; the machine is left as it is; outputs in $W"
	exit 1
fi
say "== down"
stand "$ROOT" down --yes --volumes 2>&1 | hide | sed 's/^/   /'
root "$UNDO" >/dev/null 2>&1
say "   the backup target, release $RO's agent kept beside and its drop-in removed"
left=$(root "$CLEAN")
[ -z "$left" ] || die "the machine is not clean after down: $(printf '%s' "$left" | tr '\n' ';')"
say "the machine is clean again"
say "PASS raise-rehearsal: release $RO to $RN under data, after the store's backup, with the server stopped straight after its first start under release $RN and killed while release $RO's log snapshot was the newest, then a reboot, an agent restart and a drill, with no manual step, in $(($(date +%s) - T0)) s; outputs in $W"
