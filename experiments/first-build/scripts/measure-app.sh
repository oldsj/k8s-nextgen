#!/usr/bin/env bash
# The whole installation's cost, measured in states (plans/one-application.md, slice M). It
# drives one install through the states in order, each marked by two notes that
# scripts/measure.sh's sampler and prober see, and prints one table across them. The samples
# stay in the measurement's output folder, outside the repository, as measure.sh insists.
#
#   scripts/measure-app.sh -c SETTINGS run [STATE...]   the states in order: all, or those named
#   scripts/measure-app.sh -c SETTINGS table [--tsv]     the one table, from the output folder alone
#   scripts/measure-app.sh -c SETTINGS check             the steps M.1 to M.5
#   scripts/measure-app.sh selftest                     on the laptop, with no machine (below)
#
# The states, in order. A state whose variable is not set prints SKIP with the variable's name.
#   rest             the install at rest, nothing declared                 STATE_SECONDS
#   app              APP_UP run on the node: the application declared      STATE_SECONDS
#   use              LOAD_CMD run on the laptop for the state, then ended   STATE_SECONDS
#   more             MORE_UP run on the node: five more applications       STATE_SECONDS
#   backup           BACKUP_UP on the node at the start, BACKUP_DOWN at the end; the agent's
#                    journal lines of each backup run kept in app-backup.tsv  STATE_SECONDS
#   restart-server, restart-agent, restart-gateway   systemctl restart of the unit (RESTARTS=1)
#   reboot           systemctl reboot (REBOOT=1)
#   setting          SETTING_CHANGE run on the node: one setting changed
#   upgrade          UPGRADE run on the node: an image upgraded by digest
# The last six last RESTART_SECONDS each.
#
# Settings: those of scripts/measure.sh (the same file, given with -c), and:
#   MEASURE_OUT      required here, never the default: the output folder of this measurement
#   APP_SSH          the command that runs a shell as root on the node, given `bash -s` and the
#                    state's command on its standard input (default MEASURE_SSH)
#   STATE_SECONDS    1800; RESTART_SECONDS 600
#   APP_UP, MORE_UP, BACKUP_UP, BACKUP_DOWN, SETTING_CHANGE, UPGRADE   commands run on the node,
#                    for example APP_UP="nextgen apply -f /root/tasks/app.ts --wait"
#   LOAD_CMD         a command run on the laptop for the length of "use", killed at its end
#   RESTARTS, REBOOT 1 to run those states
# run needs the measurement running in MEASURE_OUT (measure.sh -c SETTINGS start), with
# MEASURE_SSH set so that the sampler runs, and a targets file whose first target is the
# application's page: the seconds not answered come from that prober.
#
# check prints, word for word, the PASS lines of plans/one-application.md, slice M. M.1 reads
# the first full sample in MEASURE_OUT taken while an instance ran (or takes one if the folder
# has none); M.2 to M.4 read the table; M.5 reads
# MEASURE_OUT/avoidable.tsv, three lines "FIGURE<TAB>WHAT WOULD REMOVE IT" that a person writes
# from the table's LARGEST list. Each step that lacks its machine, its state or its file prints
# SKIP and its reason. It exits 1 if a step fails.
#
# selftest, on the laptop, in a folder of its own under TMPDIR: the sampler of measure.sh run
# by bash against a made-up machine (its /proc, its cgroups, the build's folders, and stand-ins
# for the commands a Linux machine has and the laptop lacks), one full sample and the figures
# read from it; light samples every second after a note; M.1's check on that sample, and on one
# taken with the cgroup mount pointed at a folder that does not exist; the report on a made-up
# file in the format written before this change; the table on made-up states.
set -u

SELF=$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")
SCRIPTS=$(dirname "$SELF")
MEASURE=$SCRIPTS/measure.sh
REPORT=$SCRIPTS/measure_report.py

die() {
	echo "measure-app.sh: $*" >&2
	exit 1
}
say() { printf '%s\n' "$*"; }

CONF=
if [ "${1:-}" = "-c" ]; then
	[ $# -ge 2 ] || die "-c needs a settings file"
	CONF=$2
	shift 2
	[ -f "$CONF" ] || die "no settings file $CONF"
	# shellcheck disable=SC1090
	. "$CONF"
fi
VERB=${1:-}
[ -n "$VERB" ] || {
	sed -n '2,/^set -u/p' "$SELF" | sed '$d' | sed 's/^# \{0,1\}//'
	exit 1
}
shift

STATE_SECONDS=${STATE_SECONDS:-1800}
RESTART_SECONDS=${RESTART_SECONDS:-600}
APP_SSH=${APP_SSH:-${MEASURE_SSH:-}}
ALL_STATES="rest app use more backup restart-server restart-agent restart-gateway reboot setting upgrade"

# m VERB...: measure.sh with the same settings.
m() {
	if [ -n "$CONF" ]; then bash "$MEASURE" -c "$CONF" "$@"; else bash "$MEASURE" "$@"; fi
}
need_out() {
	[ -n "${MEASURE_OUT:-}" ] || die "MEASURE_OUT is not set: a measurement of states has a folder of its own, never measure.sh's default"
	OUT=$MEASURE_OUT
}
# node CMD: one command on the node, as root.
node() {
	[ -n "$APP_SSH" ] || die "APP_SSH (or MEASURE_SSH) is not set"
	printf '%s\n' "$1" | $APP_SSH bash -s
}
alive() { [ -f "$OUT/$1.pid" ] && kill -0 "$(cat "$OUT/$1.pid")" 2>/dev/null; }
utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---- run ----------------------------------------------------------------------------------

# state NAME SECONDS: the begin note, the wait, the end note.
state_begin() { m note "state $1 begin" >/dev/null; say "$(utc) state $1 begin, for $2 s"; }
state_end() { m note "state $1 end" >/dev/null; say "$(utc) state $1 end"; }

run_state() {
	local s=$1 t0 lp
	case $s in
	rest)
		state_begin rest "$STATE_SECONDS"; sleep "$STATE_SECONDS"; state_end rest ;;
	app | more | setting | upgrade)
		local var secs=$RESTART_SECONDS
		case $s in app) var=APP_UP secs=$STATE_SECONDS ;; more) var=MORE_UP secs=$STATE_SECONDS ;; setting) var=SETTING_CHANGE ;; upgrade) var=UPGRADE ;; esac
		[ -n "${!var:-}" ] || { say "SKIP state $s: $var is not set"; return 0; }
		state_begin "$s" "$secs"
		node "${!var}" || say "state $s: $var exited $?"
		sleep "$secs"
		state_end "$s" ;;
	use)
		[ -n "${LOAD_CMD:-}" ] || { say "SKIP state use: LOAD_CMD is not set"; return 0; }
		state_begin use "$STATE_SECONDS"
		bash -c "$LOAD_CMD" >"$OUT/tmp/load.log" 2>&1 &
		lp=$!
		sleep "$STATE_SECONDS"
		kill "$lp" 2>/dev/null
		wait "$lp" 2>/dev/null
		state_end use ;;
	backup)
		[ -n "${BACKUP_UP:-}" ] || { say "SKIP state backup: BACKUP_UP is not set"; return 0; }
		t0=$(date +%s)
		state_begin backup "$STATE_SECONDS"
		node "$BACKUP_UP" || say "state backup: BACKUP_UP exited $?"
		sleep "$STATE_SECONDS"
		# The agent's own line for each run that ended (internal/agent/agent/backup.go): its
		# seconds, the bytes added at the target and the bytes read. Times are the laptop's.
		node "journalctl -u nextgen-agent --since @$t0 --no-pager -o cat | grep -E 'backup run .*: done:'" |
			while IFS= read -r l; do printf '%s\t%s\n' "$(utc)" "$(printf '%s' "$l" | tr '\t' ' ')"; done >>"$OUT/app-backup.tsv"
		[ -z "${BACKUP_DOWN:-}" ] || node "$BACKUP_DOWN" || say "state backup: BACKUP_DOWN exited $?"
		state_end backup ;;
	restart-server | restart-agent | restart-gateway)
		[ "${RESTARTS:-0}" = 1 ] || { say "SKIP state $s: RESTARTS is not 1"; return 0; }
		state_begin "$s" "$RESTART_SECONDS"
		node "systemctl restart nextgen-${s#restart-}" || say "state $s: systemctl exited $?"
		sleep "$RESTART_SECONDS"
		state_end "$s" ;;
	reboot)
		[ "${REBOOT:-0}" = 1 ] || { say "SKIP state reboot: REBOOT is not 1"; return 0; }
		state_begin reboot "$RESTART_SECONDS"
		node "systemctl reboot" >/dev/null 2>&1
		sleep "$RESTART_SECONDS"
		state_end reboot ;;
	*) die "no state $s (states: $ALL_STATES)" ;;
	esac
}

run() {
	local s
	need_out
	[ -n "${MEASURE_SSH:-}" ] || die "MEASURE_SSH is not set: the sampler cannot run"
	alive sample || die "the sampler is not running in $OUT: start the measurement first (measure.sh -c SETTINGS start)"
	alive probe || die "the prober is not running in $OUT: start the measurement first (measure.sh -c SETTINGS start)"
	mkdir -p "$OUT/tmp"
	# shellcheck disable=SC2086
	[ $# -gt 0 ] || set -- $ALL_STATES
	for s in "$@"; do
		run_state "$s"
	done
	table
}

# ---- table, check -------------------------------------------------------------------------

table() {
	need_out
	python3 -I "$REPORT" --out "$OUT" --states --settle "${SAMPLE_DENSE_FOR:-600}" "$@"
}

# tsv: the table's figures, one "section<TAB>key<TAB>figure<TAB>value" a line.
tsv() { python3 -I "$REPORT" --out "$OUT" --states --settle "${SAMPLE_DENSE_FOR:-600}" --tsv 2>/dev/null; }
ran() { tsv | awk -F'\t' -v s="$1" '$1=="state" && $2==s && $3=="samples" && $4>0 {f=1} END{exit !f}'; }

check() {
	local n=0 t s st missing
	need_out
	# M.1: the first full sample.
	if [ -z "${MEASURE_SSH:-}" ] || [ -n "${MEASURE_FAKE_ROOT:-}" ]; then
		say "SKIP M.1: MEASURE_SSH is not set: no real install"
	else
		[ -s "$OUT/sample.tsv" ] || m sample --once >/dev/null 2>&1
		if t=$(python3 -I "$REPORT" --out "$OUT" --check-sample first); then
			say "$t"
			say "PASS M.1 the sampler's first sample on a real install has a figure for every component, with no empty field"
		else
			say "$t"
			say "FAIL M.1: the lines above name each empty field"
			n=$((n + 1))
		fi
	fi
	# M.2: every state that ran has memory, CPU and disk for each component, and the machine.
	st=$(tsv | awk -F'\t' '$1=="state" && $3=="samples" && $4>0 {print $2}')
	if [ -z "$st" ]; then
		say "SKIP M.2: no state in $OUT (run first)"
	else
		missing=
		for s in $st; do
			for c in server agent gateway supervisors; do
				tsv | awk -F'\t' -v k="$s $c" '$1=="state_memory" && $2==k {f=1} END{exit !f}' || missing="$missing $s:$c:memory"
				tsv | awk -F'\t' -v k="$s $c" '$1=="state_cpu" && $2==k {f=1} END{exit !f}' || missing="$missing $s:$c:cpu"
			done
			tsv | awk -F'\t' -v k="$s machine" '$1=="state_memory" && $2==k && $3=="mem_available_min" {f=1} END{exit !f}' || missing="$missing $s:machine-left"
			tsv | awk -F'\t' -v k="$s disk:root" '$1=="state_disk" && $2==k {f=1} END{exit !f}' || missing="$missing $s:disk"
		done
		if [ -z "$missing" ]; then
			table
			say "PASS M.2 the table: memory, CPU and disk for each component in each state, and what the machine has left"
		else
			say "FAIL M.2: missing from the table:$missing"
			n=$((n + 1))
		fi
	fi
	# M.3: the backup.
	if ! ran backup; then
		say "SKIP M.3: the state backup did not run"
	else
		missing=
		tsv | awk -F'\t' '$1=="backup" && $3=="seconds" {f=1} END{exit !f}' || missing="$missing seconds"
		tsv | awk -F'\t' '$1=="backup" && $3=="bytes_added" {f=1} END{exit !f}' || missing="$missing bytes-sent"
		tsv | awk -F'\t' '$1=="backup" && $2=="agent" && $3 ~ /_max$/ {f=1} END{exit !f}' || missing="$missing agent-memory"
		tsv | awk -F'\t' '$1=="backup" && $2=="restic" && $3 ~ /_max$/ {f=1} END{exit !f}' || missing="$missing restic-memory"
		tsv | awk -F'\t' '$1=="backup" && $2=="snapshot" && $3=="room_max" {f=1} END{exit !f}' || missing="$missing snapshot-room"
		if [ -z "$missing" ]; then
			say "PASS M.3 the backup: its seconds, its bytes sent, the largest memory of the agent and of restic during it, and the room its snapshot took"
		else
			say "FAIL M.3: not in the table:$missing (a backup shorter than SAMPLE_DENSE_EVERY can fall between two samples)"
			n=$((n + 1))
		fi
	fi
	# M.4: the seconds not answered.
	missing=''
	st=''
	for s in restart-server restart-agent restart-gateway reboot setting upgrade; do
		if ran "$s"; then
			st="$st $s"
			tsv | awk -F'\t' -v s="$s" '$1=="state_down" && index($2, s " ")==1 && $3=="seconds" {f=1} END{exit !f}' || missing="$missing $s"
		fi
	done
	if [ "$st" != " restart-server restart-agent restart-gateway reboot setting upgrade" ]; then
		say "SKIP M.4: not every one of the six states ran (ran:${st:- none})"
	elif [ -n "$missing" ]; then
		say "FAIL M.4: no probe in:$missing"
		n=$((n + 1))
	else
		say "PASS M.4 the seconds not answered, for each restart, the reboot, the setting and the upgrade"
	fi
	# M.5: three costs named by a person, each with its figure.
	if [ ! -s "$OUT/avoidable.tsv" ]; then
		say "SKIP M.5: $OUT/avoidable.tsv is not written: a person names three costs from the table's LARGEST list"
	elif [ "$(awk -F'\t' 'NF >= 2 && $1 ~ /[0-9]/ && $2 != ""' "$OUT/avoidable.tsv" | wc -l | tr -d ' ')" -ge 3 ]; then
		awk -F'\t' 'NF >= 2 {print "  " $1 ": " $2}' "$OUT/avoidable.tsv" | head -3
		say "PASS M.5 the three largest costs that could be avoided are named, each with its figure and what would remove it"
	else
		say "FAIL M.5: $OUT/avoidable.tsv needs three lines FIGURE<TAB>WHAT WOULD REMOVE IT"
		n=$((n + 1))
	fi
	[ $n -eq 0 ]
}

# ---- selftest -----------------------------------------------------------------------------

# fx_proc DIR PID COMM UTIME STIME START RSS_KB PSS_KB CGROUP: one made-up process.
fx_proc() {
	local p=$1/proc/$2
	mkdir -p "$p"
	printf '%s (%s) S 1 %s %s 0 -1 4194560 100 0 0 0 %s %s 0 0 20 0 8 0 %s 123456789 900\n' "$2" "$3" "$2" "$2" "$4" "$5" "$6" >"$p/stat"
	printf 'Name:\t%s\nVmPeak:\t  99999 kB\nVmRSS:\t  %s kB\nThreads:\t8\n' "$3" "$7" >"$p/status"
	printf '00400000-7fff00000000 ---p 00000000 00:00 0                          [rollup]\nRss:              %s kB\nPss:              %s kB\nPss_Anon:          1024 kB\n' "$7" "$8" >"$p/smaps_rollup"
	printf '0::%s\n' "$9" >"$p/cgroup"
	printf '#!/bin/sh\nexit 0\n' >"$p/exe"
	chmod +x "$p/exe"
}

# fx_machine DIR: a made-up machine of release 12 with two sandboxes, a backup running, and
# stand-ins in DIR/bin for the commands a Linux machine has and the laptop lacks.
fx_machine() {
	local f=$1/fx b=$1/bin cg
	mkdir -p "$f/proc/sys/kernel/random" "$b"
	echo 0a1b2c3d-1111-2222-3333-444455556666 >"$f/proc/sys/kernel/random/boot_id"
	echo "3600.25 7000.00" >"$f/proc/uptime"
	echo "0.20 0.15 0.10 1/180 4242" >"$f/proc/loadavg"
	printf 'MemTotal:        2014000 kB\nMemFree:          300000 kB\nMemAvailable:    1200000 kB\n' >"$f/proc/meminfo"
	# 2 cores, 100 ticks a second: busy = user+nice+system+irq+softirq+steal = 3000 ticks.
	printf 'cpu  2000 100 500 50000 400 200 150 50 0 0\ncpu0 1000 50 250 25000 200 100 75 25 0 0\n' >"$f/proc/stat"
	cg=$f/sys/fs/cgroup
	fx_proc "$f" 101 nextgen 1500 500 1000 40960 30720 /system.slice/nextgen-server.service
	fx_proc "$f" 102 nextgen 800 200 1100 30720 20480 /system.slice/nextgen-agent.service
	fx_proc "$f" 103 nextgen 300 100 1200 20480 10240 /system.slice/nextgen-gateway.service
	fx_proc "$f" 201 nextgen 10 10 2000 8192 2048 /system.slice/nextgen-agent.service
	fx_proc "$f" 202 nextgen 20 10 2100 8192 2048 /system.slice/nextgen-agent.service
	fx_proc "$f" 301 runsc-sandbox 400 100 3000 51200 40960 /nextgen/tenant-home/e1aaaa
	fx_proc "$f" 302 runsc-gofer 50 50 3001 10240 5120 /nextgen/tenant-home/e1aaaa
	fx_proc "$f" 303 runsc-sandbox 200 100 3100 30720 20480 /nextgen/root/e2bbbb
	fx_proc "$f" 401 restic 150 50 4000 61440 51200 /system.slice/nextgen-agent.service
	cat >"$f/proc/101/exe" <<'EOF'
#!/bin/sh
[ "$1" = log ] && echo "log ok: indexes 1..4321 (4321 entries)"
exit 0
EOF
	cat >"$f/proc/102/exe" <<'EOF'
#!/bin/sh
[ "$1" = agent ] && [ "$2" = volumes ] || exit 1
cat <<'J'
[
  {
    "lv": "ngv-v1",
    "name": "tasks-db",
    "size_bytes": 268435456,
    "mounted": "/var/lib/nextgen/agent/volumes/v1"
  },
  {
    "lv": "ngv-v2",
    "name": "tasks-files",
    "size_bytes": 536870912,
    "mounted": ""
  }
]
J
EOF
	for u in server agent gateway; do
		mkdir -p "$cg/system.slice/nextgen-$u.service"
		printf 'usage_usec 9000000\nuser_usec 6000000\nsystem_usec 3000000\n' >"$cg/system.slice/nextgen-$u.service/cpu.stat"
	done
	echo 52428800 >"$cg/system.slice/nextgen-server.service/memory.current"
	echo 157286400 >"$cg/system.slice/nextgen-agent.service/memory.current"
	echo 26214400 >"$cg/system.slice/nextgen-gateway.service/memory.current"
	mkdir -p "$cg/nextgen/tenant-home/e1aaaa" "$cg/nextgen/root/e2bbbb" "$cg/nextgen/tenant-home/e3ended"
	printf '301\n302\n' >"$cg/nextgen/tenant-home/e1aaaa/cgroup.procs"
	echo 104857600 >"$cg/nextgen/tenant-home/e1aaaa/memory.current"
	echo 125829120 >"$cg/nextgen/tenant-home/e1aaaa/memory.peak"
	printf 'usage_usec 5000000\n' >"$cg/nextgen/tenant-home/e1aaaa/cpu.stat"
	echo 303 >"$cg/nextgen/root/e2bbbb/cgroup.procs"
	echo 41943040 >"$cg/nextgen/root/e2bbbb/memory.current"
	echo 50331648 >"$cg/nextgen/root/e2bbbb/memory.peak"
	printf 'usage_usec 3000000\n' >"$cg/nextgen/root/e2bbbb/cpu.stat"
	: >"$cg/nextgen/tenant-home/e3ended/cgroup.procs"
	# The build's folders, each with bytes of a known size.
	local sd=$f/var/lib/nextgen/server ad=$f/var/lib/nextgen/agent ic=$f/var/lib/nextgen/images
	mkdir -p "$sd/raft/history" "$sd/snap" "$ad/exec/e1aaaa/bundle/rootfs" "$ad/exec/e2bbbb/bundle/rootfs" \
		"$ad/restic-cache" "$ad/backup-runs" "$ad/volumes/v1" "$ic/blobs/sha256" "$f/var/log/journal"
	head -c 1000 /dev/zero >"$sd/raft/log.1"
	head -c 500 /dev/zero >"$sd/raft/history/h.1"
	head -c 3000 /dev/zero >"$sd/state.db"
	head -c 200 /dev/zero >"$sd/state.db-wal"
	head -c 7000 /dev/zero >"$ad/exec/e1aaaa/bundle/rootfs/bin"
	head -c 3000 /dev/zero >"$ad/exec/e2bbbb/bundle/rootfs/bin"
	# gVisor's filestore in a running sandbox's root: 1 GiB apparent, nothing allocated.
	truncate -s 1G "$ad/exec/e1aaaa/bundle/rootfs/.gvisor.filestore.e1aaaa"
	# As a real node writes it: the instance by identifier, the workload's name in the assignment.
	printf '{\n  "id": "e1aaaa",\n  "instance": "01a26fb0-de5d",\n  "bundle": "x",\n  "assignment": {\n    "instance": "01a26fb0-de5d",\n    "workload_name": "tasks-db"\n  }\n}\n' >"$ad/exec/e1aaaa/record.json"
	printf '{\n  "id": "e2bbbb",\n  "instance": "gw-page",\n  "bundle": "x"\n}\n' >"$ad/exec/e2bbbb/record.json"
	head -c 4000 /dev/zero >"$ad/restic-cache/c"
	head -c 100 /dev/zero >"$ad/backup-runs/r"
	head -c 999999 /dev/zero >"$ad/volumes/v1/data"
	head -c 20000 /dev/zero >"$ic/blobs/sha256/l1"
	head -c 6000 /dev/zero >"$f/var/log/journal/system.journal"
	cat >"$b/ps" <<EOF
#!/bin/sh
cat <<'P'
  101 /usr/local/bin/nextgen server --dir $sd --tokens /etc/nextgen/tokens --listen 127.0.0.1:7643
  102 /usr/local/bin/nextgen agent --server https://127.0.0.1:7643 --node n1 --dir $ad --image-cache $ic --volume-group ngvg --gateway-user nextgen-gw
  103 /usr/local/bin/nextgen gateway --socket /run/nextgen/gateway.sock
  104 /usr/local/bin/nextgen agent drain --dir $ad
  201 /usr/local/bin/nextgen supervise $ad/exec/e1aaaa
  202 /usr/local/bin/nextgen supervise $ad/exec/e2bbbb
  301 runsc-sandbox --root /run/runsc boot e1aaaa
  302 runsc-gofer --root /run/runsc gofer e1aaaa
  303 runsc-sandbox --root /run/runsc boot e2bbbb
  401 /usr/bin/restic backup --json --host n1 /run/nextgen/backup/tasks-db
  999 grep nextgen server
P
EOF
	cat >"$b/date" <<'EOF'
#!/bin/sh
if [ "$1" = "+%s%3N" ]; then echo "$(/bin/date +%s)000"; else exec /bin/date "$@"; fi
EOF
	cat >"$b/getconf" <<'EOF'
#!/bin/sh
case $1 in CLK_TCK) echo 100 ;; _NPROCESSORS_ONLN) echo 2 ;; *) exec /usr/bin/getconf "$@" ;; esac
EOF
	cat >"$b/sha256sum" <<'EOF'
#!/bin/sh
exec shasum -a 256 "$@"
EOF
	# du -sx -B1 -- PATH...: the bytes of the regular files under each path, as allocated: a
	# file's size, or its allocated blocks when fewer (a sparse file). du -sbx gives sizes.
	cat >"$b/du" <<'EOF'
#!/bin/sh
f='%z %b'
while [ $# -gt 0 ]; do case $1 in --) shift; break ;; -sbx | -b) f='%z %z'; shift ;; -*) shift ;; *) break ;; esac; done
for p in "$@"; do
	[ -e "$p" ] || { echo "du: $p: no such file" >&2; continue; }
	printf '%s\t%s\n' "$(/usr/bin/find "$p" -type f -exec /usr/bin/stat -f "$f" {} + | awk -v b="$f" '{a = (b == "%z %z") ? $2 : $2 * 512; s += ($1 < a ? $1 : a)} END{print s+0}')" "$p"
done
EOF
	# find ... -printf '%s\n': the same find, each file's size by stat.
	cat >"$b/find" <<'EOF'
#!/bin/bash
a=()
while [ $# -gt 0 ]; do
	if [ "$1" = -printf ]; then shift 2; continue; fi
	a+=("$1"); shift
done
exec /usr/bin/find "${a[@]}" -exec /usr/bin/stat -f %z {} +
EOF
	cat >"$b/df" <<'EOF'
#!/bin/sh
for p; do :; done
echo "Used Size"
case $p in /) echo "4294967296 21474836480" ;; *) echo "10485760 260046848" ;; esac
EOF
	cat >"$b/vgs" <<'EOF'
#!/bin/sh
echo "  8585740288  6442450944"
EOF
	cat >"$b/lvs" <<'EOF'
#!/bin/sh
echo "  ngsnap-v1   67108864 12.50"
echo "  ngv-v1     268435456"
echo "  ngv-v2     536870912"
EOF
	chmod +x "$b"/*
}

selftest() {
	local d n=0 out s f lp rj
	command -v python3 >/dev/null 2>&1 || die "selftest needs python3"
	d=$(mktemp -d "${TMPDIR:-/tmp}/measure-app-selftest.XXXXXX") || die "no temporary folder"
	fx_machine "$d"
	ck() { # ck NAME CONDITION-COMMAND...
		local name=$1
		shift
		if "$@"; then say "selftest PASS: $name"; else say "selftest FAIL: $name"; n=$((n + 1)); fi
	}
	has() { grep -qE -- "$2" "$1"; }
	val() { awk -F'\t' -v c="$2" -v f="$3" '$2==c && $3==f {v=$4} END{print v}' "$1"; }
	sm() { # sm OUTDIR [VAR=VALUE...] VERB...: measure.sh against the made-up machine
		local o=$1
		shift
		env MEASURE_OUT="$o" MEASURE_SSH="env PATH=$d/bin:/usr/bin:/bin" MEASURE_SUDO=no MEASURE_FAKE_ROOT="$d/fx" \
			MEASURE_TARGETS=/dev/null "$@"
	}

	# 1. One full sample of the made-up machine, run by /bin/bash as the machine's bash would.
	sm "$d/one" bash "$MEASURE" sample --once || say "selftest: the sample exited $?"
	s=$d/one/sample.tsv
	ck "the sample has no error" sh -c "! grep -q '	sample	error	' '$s'"
	ck "PSS beside RSS: the server's PSS is 30 MiB and its RSS 40 MiB" \
		test "$(val "$s" server pss_b):$(val "$s" server rss_b)" = "31457280:41943040"
	ck "the agent's unit cgroup: 150 MiB" test "$(val "$s" agent cg_mem_b)" = 157286400
	ck "the supervisors: 2, their PSS summed (4 MiB)" test "$(val "$s" supervisors count):$(val "$s" supervisors pss_b)" = "2:4194304"
	ck "restic during the backup: 1, PSS 50 MiB" test "$(val "$s" restic count):$(val "$s" restic pss_b)" = "1:52428800"
	ck "each sandbox by its cgroup, named from record.json (its workload_name, else its instance): tasks-db 100 MiB, gw-page 40 MiB" \
		test "$(val "$s" inst:tasks-db cg_mem_b):$(val "$s" inst:gw-page cg_mem_b)" = "104857600:41943040"
	ck "a sandbox's PSS is the sum of its processes' (sandbox and gofer, 45 MiB)" test "$(val "$s" inst:tasks-db pss_b)" = 47185920
	ck "an ended execution's empty cgroup is left out" sh -c "! grep -q 'e3ended' '$s'"
	ck "two sandboxes, as many as supervisors" test "$(val "$s" processes instances)" = 2
	ck "the machine's CPU: 3000 ticks busy of 53400" test "$(val "$s" machine cpu_busy_usec):$(val "$s" machine cpu_total_usec)" = "30000000:534000000"
	rj=$(cat "$d"/fx/var/lib/nextgen/agent/exec/*/record.json | wc -c | tr -d ' ')
	ck "the unpacked roots by themselves, as allocated (a sparse 1 GiB filestore counts nothing): 10000 B and the records beside them" test "$(val "$s" disk:agent-roots used_b)" = $((10000 + rj))
	ck "restic's cache by itself: 4000 B" test "$(val "$s" disk:agent-restic-cache used_b)" = 4000
	ck "the agent's folder still counts every child but volumes and the cache" test "$(val "$s" disk:agent-dir used_b)" = $((14100 + rj))
	ck "the image cache: 20000 B" test "$(val "$s" disk:agent-image-cache used_b)" = 20000
	ck "the journal: 6000 B" test "$(val "$s" disk:journal used_b)" = 6000
	ck "the store's log by itself: 1500 B" test "$(val "$s" disk:server-store-log used_b)" = 1500
	ck "the store's last index from log verify" test "$(val "$s" store:server last_index)" = 4321
	ck "a volume's size and use" test "$(val "$s" volume:tasks-db lv_size_b):$(val "$s" volume:tasks-db fs_used_b)" = "268435456:10485760"
	ck "a backup's snapshot: one, 64 MiB given, 8 MiB used" \
		test "$(val "$s" vg:ngvg snapshots):$(val "$s" vg:ngvg snap_room_b):$(val "$s" vg:ngvg snap_used_b)" = "1:67108864:8388608"
	ck "agent drain and a grep are not counted" test "$(val "$s" processes agent)" = 1
	out=$(python3 -I "$REPORT" --out "$d/one" --check-sample first)
	ck "M.1's check finds a figure for every component in it" test $? -eq 0
	say "$out" | sed 's/^/    /'

	# 2. The plan's break, as a setting: the cgroup mount pointed at a folder that does not exist.
	sm "$d/nocg" MEASURE_CGROUP=/no/such/cgroup bash "$MEASURE" sample --once >/dev/null 2>&1
	out=$(python3 -I "$REPORT" --out "$d/nocg" --check-sample first)
	ck "with the cgroup mount pointed at a folder that does not exist, M.1's check fails" test $? -ne 0
	ck "... naming the empty field: server cg_mem_b" sh -c "printf '%s\n' \"\$1\" | grep -q '^M.1 empty: server cg_mem_b$'" _ "$out"
	say "$out" | sed 's/^/    /' | head -4

	# 3. After a note, a light sample every second, for 6 s, then full again.
	mkdir -p "$d/dense"
	sm "$d/dense" SAMPLE_EVERY=30 SAMPLE_DENSE_EVERY=1 SAMPLE_DENSE_FOR=6 bash "$MEASURE" sample >"$d/dense/log" 2>&1 &
	lp=$!
	sleep 2
	sm "$d/dense" bash "$MEASURE" note "state test begin" >/dev/null
	sleep 11
	kill "$lp" 2>/dev/null
	wait "$lp" 2>/dev/null
	f=$d/dense/sample.tsv
	ck "before the note, one full sample (every_s 30)" test "$(awk -F'\t' '$2=="sample" && $3=="every_s"' "$f" | head -1 | cut -f4)" = 30
	ck "after the note, at least 3 light samples every second" \
		test "$(awk -F'\t' '$2=="sample" && $3=="light" && $4=="1"' "$f" | wc -l | tr -d ' ')" -ge 3
	ck "a light sample has no du and no hash" sh -c "! awk -F'\t' '\$2==\"sample\" && \$3==\"light\" && \$4==\"1\" {t[\$1]=1} (\$1 in t) && (\$3==\"exe_sha\" || \$2==\"disk:agent-dir\") {f=1} END{exit !f}' '$f'"
	ck "after the dense time, full again" test "$(awk -F'\t' '$2=="sample" && $3=="light"' "$f" | tail -1 | cut -f4)" = 0
	out=$(python3 -I "$REPORT" --out "$d/dense")
	ck "the report says how many samples were light, and no sampler gap" \
		sh -c "printf '%s\n' \"\$1\" | grep -qE 'samples, .* of them light' && ! printf '%s\n' \"\$1\" | grep -q 'sampler gap'" _ "$out"
	ck "the report's AROUND EACH NOTE gives the machine's least memory left and restic's largest" \
		sh -c "printf '%s\n' \"\$1\" | grep -qE 'state test begin: [0-9]+ samples; machine left at least 1171.9 MiB;.*restic pss 50.0 MiB'" _ "$out"

	# 4. The report on a file written before this change: no PSS, no restic, no light, no CPU of
	# the machine, no snapshots. Made up in that format, two samples 300 s apart.
	mkdir -p "$d/old"
	{
		for t in 2026-12-10T10:00:00Z 2026-12-10T10:05:00Z; do
			cpu=1000000
			[ $t = 2026-12-10T10:00:00Z ] || cpu=4000000
			printf '%s\tsample\tevery_s\t300\n%s\tsample\taccess\troot\n%s\tmachine\tboot_id\tabcd1234\n' $t $t $t
			printf '%s\tmachine\tmem_available_b\t1258291200\n%s\tmachine\tload1\t0.10\n' $t $t
			printf '%s\tserver\tident\t101:1000\n%s\tserver\tcpu_usec\t%s\n%s\tserver\trss_b\t41943040\n' $t $t $cpu $t
			printf '%s\tserver\tunit\tnextgen-server.service\n%s\tserver\tcg_mem_b\t52428800\n%s\tserver\texe_sha\t0123456789ab\n' $t $t $t
			printf '%s\tsupervisors\tcount\t2\n%s\tsupervisors\trss_b\t16777216\n' $t $t
			printf '%s\tinst:tasks-db\tident\te1aaaa\n%s\tinst:tasks-db\tcg_mem_b\t104857600\n%s\tinst:tasks-db\trss_b\t62914560\n' $t $t $t
			printf '%s\tdisk:server-dir\tused_b\t%s\n%s\tdisk:root\tused_b\t4294967296\n' $t "$([ $t = 2026-12-10T10:00:00Z ] && echo 1000000 || echo 1100000)" $t
		done
	} >"$d/old/sample.tsv"
	printf '2026-12-10T09:00:00Z\tan old note\n' >"$d/old/interventions.tsv"
	out=$(python3 -I "$REPORT" --out "$d/old" 2>&1)
	ck "an old file: the report runs" sh -c "printf '%s\n' \"\$1\" | grep -q '^INTERVENTIONS' && ! printf '%s\n' \"\$1\" | grep -q Traceback" _ "$out"
	ck "an old file: the server's rss, cgroup and CPU as before (1.00% of one core)" \
		sh -c "printf '%s\n' \"\$1\" | grep -qE '^    server, rss 40.0 MiB / 40.0 MiB, cgroup 50.0 MiB / 50.0 MiB, cpu 1.00% / 1.00%$'" _ "$out"
	ck "an old file: the supervisors' rss alone, no pss" sh -c "printf '%s\n' \"\$1\" | grep -qE '^    supervisors, rss 16.0 MiB / 16.0 MiB$'" _ "$out"
	ck "an old file: disk growth per day" sh -c "printf '%s\n' \"\$1\" | grep -qE 'disk:server-dir used_b .*27.5 MiB/day over 5 min 0 s'" _ "$out"
	say "$out" | sed -n '/^RESOURCES/,/^EVENTS/p' | sed 's/^/    /' | head -12
	# The old file and the new sample in one folder, as a measurement that takes the new
	# sampler after a stop and start leaves it.
	cat "$d/old/sample.tsv" "$d/one/sample.tsv" >"$d/old/mixed.tsv"
	mkdir -p "$d/mixed" && mv "$d/old/mixed.tsv" "$d/mixed/sample.tsv"
	out=$(python3 -I "$REPORT" --out "$d/mixed" 2>&1)
	ck "an old file with new samples after it: the report runs, server rss and pss" \
		sh -c "printf '%s\n' \"\$1\" | grep -qE '^    server, rss .*, pss 30.0 MiB / 30.0 MiB, cgroup' && ! printf '%s\n' \"\$1\" | grep -q Traceback" _ "$out"

	# 5. The table on made-up states: rest, app, backup, restart-agent; an outage of 20 s in
	# restart-agent; one backup run reported.
	mkdir -p "$d/states"
	python3 -I - "$d/states" <<'PY'
import sys, datetime as dt
d = sys.argv[1]
t0 = dt.datetime(2026, 12, 11, 10, 0, 0, tzinfo=dt.timezone.utc).timestamp()
def ts(x):
    return dt.datetime.fromtimestamp(x, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
states = [("rest", 1800, 0), ("app", 1800, 1), ("backup", 1800, 2), ("restart-agent", 600, 3)]
notes, samples, probes, backup = [], [], [], []
t = t0
cpu = {"server": 0, "agent": 0, "gateway": 0, "supervisors": 0}
for name, secs, k in states:
    notes.append(f"{ts(t)}\tstate {name} begin")
    for i in range(0, secs + 1, 60):
        x = t + i
        S = lambda c, f, v: samples.append(f"{ts(x)}\t{c}\t{f}\t{v}")
        S("sample", "every_s", 60); S("sample", "light", 0)
        S("machine", "boot_id", "abcd1234"); S("machine", "mem_available_b", 1200 * 2**20 - k * 100 * 2**20)
        S("machine", "cpu_busy_usec", int((x - t0) * 0.1e6)); S("machine", "cpu_total_usec", int((x - t0) * 2e6))
        for c, mb in (("server", 30), ("agent", 20), ("gateway", 10), ("supervisors", 4)):
            cpu[c] += 60 * 0.01e6 * (k + 1)
            S(c, "ident", "1:1" if not (name == "restart-agent" and c == "agent" and i > 0) else "2:2")
            S(c, "cpu_usec", int(cpu[c])); S(c, "pss_b", (mb + k) * 2**20); S(c, "rss_b", (mb + 10) * 2**20)
        if k >= 1:
            S("inst:tasks", "ident", "e1"); S("inst:tasks", "cg_mem_b", 60 * 2**20); S("inst:tasks", "pss_b", 50 * 2**20)
        if name == "backup" and 120 <= i <= 240:
            S("restic", "count", 1); S("restic", "pss_b", 70 * 2**20); S("restic", "rss_b", 80 * 2**20)
            S("vg:ngvg", "snap_room_b", 64 * 2**20); S("vg:ngvg", "snap_used_b", 3 * 2**20)
        else:
            S("restic", "count", 0); S("restic", "pss_b", 0); S("restic", "rss_b", 0)
            S("vg:ngvg", "snap_room_b", 0); S("vg:ngvg", "snap_used_b", 0)
        S("disk:root", "used_b", 4 * 2**30 + k * 2**20); S("disk:server-store-log", "used_b", 10**6 + i * 100)
    for i in range(0, secs, 10):
        x = t + i
        probes.append(f"{ts(x)}\t-\theartbeat\t10\t-")
        down = name == "restart-agent" and 300 <= i < 320
        probes.append(f"{ts(x)}\tpage\t{'curl:7' if down else '200'}\t0.01\t{'fail' if down else 'ok'}")
    if name == "backup":
        backup.append(f"{ts(t + 300)}\tbackup run r1 of tasks-db: done: backup 0123abcd, 5242880 bytes added of 20971520 read, 3 backups listed at the target, 42.5 s (restic 0.16.4)")
    t += secs
    notes.append(f"{ts(t)}\tstate {name} end")
    t += 1
for fn, rows in (("interventions.tsv", notes), ("sample.tsv", samples), ("probe.tsv", probes), ("app-backup.tsv", backup)):
    open(f"{d}/{fn}", "w").write("\n".join(rows) + "\n")
PY
	out=$(env -u MEASURE_SSH -u APP_SSH -u MEASURE_FAKE_ROOT MEASURE_OUT="$d/states" bash "$SELF" table 2>&1)
	ck "the table names the four states" sh -c "printf '%s\n' \"\$1\" | grep -cE '^  (rest|app|backup|restart-agent) +2026' | grep -qx 4" _ "$out"
	ck "the table: the server's PSS in each state, median after the first 600 s (largest)" \
		sh -c "printf '%s\n' \"\$1\" | grep -qE '^  server pss +30.0 \(30.0\) +31.0 \(31.0\) +32.0 \(32.0\) +33.0 \(33.0\)$'" _ "$out"
	ck "the table: the machine left in each state" sh -c "printf '%s\n' \"\$1\" | grep -qE '^  machine left \(median \(smallest\)\) +1200.0 \(1200.0\) +1100.0'" _ "$out"
	ck "the table: CPU of the server, 1% of one core at rest, 4% in restart-agent" \
		sh -c "printf '%s\n' \"\$1\" | grep -qE '^  server cpu +1.00 \(1.00\) +2.00 \(2.00\) +3.00 \(3.00\) +~4.00 \(4.00\)$'" _ "$out"
	ck "the table: the machine busy, 5% of all cores" sh -c "printf '%s\n' \"\$1\" | grep -qE '^  machine busy, % of all cores +5.00'" _ "$out"
	ck "the table: 20 s not answered in restart-agent and none elsewhere" \
		sh -c "printf '%s\n' \"\$1\" | grep -qE '^  page +0 \(0\) +0 \(0\) +0 \(0\) +20 \(20\)$'" _ "$out"
	ck "the table: the backup's seconds, bytes added, restic's largest, the snapshot's room" \
		sh -c "printf '%s\n' \"\$1\" | grep -q 'tasks-db: 42.5 s, 5.0 MiB added (sent to the target) of 20.0 MiB read' && printf '%s\n' \"\$1\" | grep -q 'largest restic pss_b: 70.0 MiB' && printf '%s\n' \"\$1\" | grep -q 'snapshot room: the largest used 3.0 MiB of 64.0 MiB given'" _ "$out"
	ck "the table: the largest three by memory" sh -c "printf '%s\n' \"\$1\" | grep -qE '^  memory  inst:tasks pss_b +50.0 MiB'" _ "$out"
	say "$out" | sed 's/^/    /'
	out=$(env -u MEASURE_SSH -u APP_SSH -u MEASURE_FAKE_ROOT MEASURE_OUT="$d/states" bash "$SELF" check 2>&1)
	ck "check on the made-up states: M.1 skipped with no install, M.2 and M.3 pass, M.4 skipped by name, M.5 skipped" \
		sh -c "printf '%s\n' \"\$1\" | grep -q '^SKIP M.1' && printf '%s\n' \"\$1\" | grep -q '^PASS M.2' && printf '%s\n' \"\$1\" | grep -q '^PASS M.3' && printf '%s\n' \"\$1\" | grep -q '^SKIP M.4: not every one of the six states ran (ran: restart-agent)' && printf '%s\n' \"\$1\" | grep -q '^SKIP M.5'" _ "$out"
	printf '%s\n' "$out" | grep -E '^(PASS|SKIP|FAIL) M' | sed 's/^/    /'

	if [ $n -eq 0 ]; then
		rm -rf "$d"
		say "measure-app selftest: PASS"
	else
		say "measure-app selftest: FAIL ($n); files kept in $d"
		return 1
	fi
}

case $VERB in
run) run "$@" ;;
table) table "$@" ;;
check) check ;;
selftest) selftest ;;
*) die "unknown verb $VERB (run, table, check, selftest)" ;;
esac
