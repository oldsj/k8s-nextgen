#!/usr/bin/env bash
# Measure a running install from outside, changing nothing on it (plans/home-cluster.md,
# "Build log: measuring an install"). It records availability, memory, CPU, disk growth and
# every manual intervention across a reboot, a release and a recovery drill.
#
#   scripts/measure.sh [-c SETTINGS] probe              GET each target every PROBE_EVERY s, until stopped
#   scripts/measure.sh [-c SETTINGS] sample [--once]    read the machine over MEASURE_SSH every SAMPLE_EVERY s
#   scripts/measure.sh [-c SETTINGS] note "TEXT"        one line in interventions.tsv, with the UTC time
#   scripts/measure.sh [-c SETTINGS] report [--since T] [--until T] [--tsv]
#   scripts/measure.sh [-c SETTINGS] start | stop | status
#   scripts/measure.sh selftest                        the prober and the report against a local web server
#
# start runs probe, and sample when MEASURE_SSH is set, in the background on the laptop, each
# holding a `caffeinate -i` assertion for as long as it runs, with pid files in the output
# folder; it refuses a second start. stop ends them. T is a UTC time such as 2026-12-12T09:00
# or 2026-12-12T09:00:00Z.
#
# Settings come from the environment, or from SETTINGS (a file of NAME=value lines, read by the
# shell; it may set any of these):
#   MEASURE_OUT         the output folder (default ~/.nextgen-measure). Refused under the repository.
#   MEASURE_TARGETS     the targets file (default MEASURE_OUT/targets.tsv). One target a line:
#                         LABEL URL STATUS [TEXT THE BODY MUST HOLD]
#                       for example
#                         page   https://www.example.test/      200  Welcome
#                         admin  https://admin.example.test/    302
#   MEASURE_CACERT      a root certificate curl trusts (curl --cacert)
#   MEASURE_RESOLVE     space-separated curl --resolve entries: www.example.test:443:192.0.2.10
#   PROBE_EVERY         seconds between rounds (10); PROBE_TIMEOUT, each request's limit (5,
#                       and always below PROBE_EVERY)
#   MEASURE_SSH         the command that runs a shell on the install's machine, given
#                       `bash -s` and the sampler on its standard input:
#                         MEASURE_SSH="ssh -o BatchMode=yes measure@host.example.test"
#                         MEASURE_SSH="orb -m nextgen-test -u root"
#   MEASURE_SUDO        auto (default: root as is, else `sudo -n` if it works, else plain) or no
#   SAMPLE_EVERY        seconds between samples (300); SAMPLE_TIMEOUT, one sample's limit (120)
#   SAMPLE_DENSE_EVERY  seconds between samples from a note until SAMPLE_DENSE_FOR seconds after
#                       it (10 and 600; SAMPLE_DENSE_FOR=0 turns it off). The sampler sees a note
#                       by the size of interventions.tsv, so a note from any copy of this script
#                       counts. A dense sample is light: no du, no `log verify`, no executable hash
#   MEASURE_CGROUP      the cgroup v2 mount on the machine (/sys/fs/cgroup)
#   MEASURE_FAKE_ROOT   for scripts/measure-app.sh selftest only: read /proc, the cgroup mount and
#                       the journal under this folder, on a made-up machine
#   MEASURE_LOG_INDEX   1 (default) runs the server's own `nextgen log verify --dir` read-only for
#                       the store's last index; 0 leaves it out (it reads the whole kept log)
#   MEASURE_IDLE_GUARD  seconds after a note during which samples are not idle (900)
#
# What it does to the target: probe sends GET only, never follows a redirect (a 302 is
# recorded as 302), and writes nothing there. sample runs one shell per sample on the machine
# that only reads: /proc (with each process's smaps_rollup for its PSS), cgroup files, ps, df,
# one du (-x, never into a volume's mount), find with -maxdepth 1, sha256sum of each process's
# executable, lvs and vgs, and the build's own read-only commands `nextgen agent volumes --json`
# and `nextgen log verify`. It writes no file there.
#
# Files in MEASURE_OUT (all TSV, UTC times):
#   probe.tsv          time, label, status (an HTTP code, curl:N for curl's error N, CODE:body
#                      when the body lacks the text), seconds, ok|fail. Each round starts with
#                      a heartbeat line (label "-", status "heartbeat", seconds = PROBE_EVERY),
#                      so the report tells "no samples" (a gap) from "down" (failures).
#   sample.tsv         time, component, figure, value: one line per figure. Components: machine
#                      (memory left, load, CPU busy), server, agent, gateway (each its RSS, PSS,
#                      CPU, its unit's cgroup), supervisors and restic (summed over their
#                      processes), inst:NAME (each sandbox by its cgroup, with the PSS of its
#                      processes), disk:* (the store, its log, the image cache, the unpacked
#                      roots, restic's cache, the journal, the root filesystem), volume:NAME and
#                      vg:VG (with the room its backup snapshots take while they stand). A file
#                      written before PSS, restic and the snapshots were added reads the same.
#   interventions.tsv  time, text.
set -u

SELF=$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")
SCRIPTS=$(dirname "$SELF")
REPO=$(cd "$SCRIPTS/../../.." && pwd -P)

die() {
	echo "measure.sh: $*" >&2
	exit 1
}
utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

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

MEASURE_OUT=${MEASURE_OUT:-$HOME/.nextgen-measure}
PROBE_EVERY=${PROBE_EVERY:-10}
PROBE_TIMEOUT=${PROBE_TIMEOUT:-5}
SAMPLE_EVERY=${SAMPLE_EVERY:-300}
SAMPLE_TIMEOUT=${SAMPLE_TIMEOUT:-120}
SAMPLE_DENSE_EVERY=${SAMPLE_DENSE_EVERY:-10}
SAMPLE_DENSE_FOR=${SAMPLE_DENSE_FOR:-600}
MEASURE_CGROUP=${MEASURE_CGROUP:-/sys/fs/cgroup}
MEASURE_FAKE_ROOT=${MEASURE_FAKE_ROOT:-}
MEASURE_SUDO=${MEASURE_SUDO:-auto}
MEASURE_LOG_INDEX=${MEASURE_LOG_INDEX:-1}
MEASURE_IDLE_GUARD=${MEASURE_IDLE_GUARD:-900}
for v in PROBE_EVERY PROBE_TIMEOUT SAMPLE_EVERY SAMPLE_TIMEOUT MEASURE_IDLE_GUARD SAMPLE_DENSE_EVERY SAMPLE_DENSE_FOR; do
	x=${!v}
	case $x in '' | *[!0-9]*) die "$v must be a whole number of seconds, not '$x'" ;; esac
done
[ "$PROBE_EVERY" -ge 2 ] || die "PROBE_EVERY must be at least 2"
[ "$PROBE_TIMEOUT" -lt "$PROBE_EVERY" ] || PROBE_TIMEOUT=$((PROBE_EVERY - 1))
[ "$SAMPLE_DENSE_EVERY" -ge 1 ] || die "SAMPLE_DENSE_EVERY must be at least 1"

# The output folder is never under the repository: resolve its nearest existing folder, then
# compare it with the repository's root.
resolve() {
	local p=$1 tail=""
	case $p in /*) ;; *) p=$(pwd -P)/$p ;; esac
	while [ ! -d "$p" ]; do
		tail=/$(basename "$p")$tail
		p=$(dirname "$p")
	done
	printf '%s%s\n' "$(cd "$p" && pwd -P)" "$tail"
}
OUT=$(resolve "$MEASURE_OUT")
case $OUT/ in "$REPO"/*) die "MEASURE_OUT ($OUT) is under the repository; give a folder outside it" ;; esac
MEASURE_TARGETS=${MEASURE_TARGETS:-$OUT/targets.tsv}
[ "$VERB" = selftest ] || mkdir -p "$OUT/tmp" || die "cannot make $OUT"

# keepawake: on the laptop, hold a no-idle-sleep assertion for as long as this shell lives.
keepawake() {
	if command -v caffeinate >/dev/null 2>&1; then
		caffeinate -i -w $$ &
	fi
}

# ---- probe -------------------------------------------------------------------------------

CURLX=()
[ -z "${MEASURE_CACERT:-}" ] || CURLX+=(--cacert "$MEASURE_CACERT")
for r in ${MEASURE_RESOLVE:-}; do CURLX+=(--resolve "$r"); done

# probe_one LABEL URL WANT TEXT: one GET, one line on standard output.
probe_one() {
	local label=$1 url=$2 want=$3 text=$4 t out rc code secs status ok body
	body=$OUT/tmp/body.$label.$$
	t=$(utc)
	out=$(curl -sS -o "$body" -w '%{http_code} %{time_total}' --max-time "$PROBE_TIMEOUT" \
		--connect-timeout "$PROBE_TIMEOUT" --max-redirs 0 --proto '=http,https' \
		--max-filesize 10485760 -H 'User-Agent: nextgen-measure' ${CURLX[@]+"${CURLX[@]}"} -- "$url" 2>/dev/null)
	rc=$?
	code=${out%% *}
	secs=${out#* }
	[ -n "$secs" ] && [ "$secs" != "$out" ] || secs=-
	ok=fail
	if [ "$rc" -ne 0 ]; then
		status=curl:$rc
	elif [ "$code" != "$want" ]; then
		status=$code
	elif [ -n "$text" ] && ! grep -qF -- "$text" "$body" 2>/dev/null; then
		status=$code:body
	else
		status=$code
		ok=ok
	fi
	rm -f "$body"
	printf '%s\t%s\t%s\t%s\t%s\n' "$t" "$label" "$status" "$secs" "$ok"
}

# targets: the targets file without comments and blank lines, checked.
targets() {
	[ -f "$MEASURE_TARGETS" ] || die "no targets file $MEASURE_TARGETS"
	awk 'NF && $1 !~ /^#/' "$MEASURE_TARGETS" | while read -r label url want text; do
		case $url in http://* | https://*) ;; *) die "target $label: not an http or https URL" ;; esac
		case $want in [1-5][0-9][0-9]) ;; *) die "target $label: the status must be three digits, not '$want'" ;; esac
		case $label in *[!A-Za-z0-9._-]*) die "target $label: a label is letters, digits, . _ -" ;; esac
		printf '%s\t%s\t%s\t%s\n' "$label" "$url" "$want" "$text"
	done
}

probe() {
	local list next now pids i label url want text
	list=$(targets) || exit 1
	[ -n "$list" ] || die "the targets file has no target"
	command -v curl >/dev/null 2>&1 || die "no curl"
	keepawake
	echo "measure.sh probe: every $PROBE_EVERY s, timeout $PROBE_TIMEOUT s, into $OUT/probe.tsv"
	next=$(date +%s)
	while :; do
		printf '%s\t-\theartbeat\t%s\t-\n' "$(utc)" "$PROBE_EVERY" >>"$OUT/probe.tsv"
		pids=
		i=0
		while IFS=$'\t' read -r label url want text; do
			probe_one "$label" "$url" "$want" "$text" >"$OUT/tmp/round.$$.$i" &
			pids="$pids $!"
			i=$((i + 1))
		done <<EOF
$list
EOF
		# shellcheck disable=SC2086
		wait $pids
		cat "$OUT/tmp/round.$$."* >>"$OUT/probe.tsv" 2>/dev/null
		rm -f "$OUT/tmp/round.$$."*
		# The next round on a fixed schedule; after a sleep of the laptop, start again from now.
		next=$((next + PROBE_EVERY))
		now=$(date +%s)
		[ "$next" -gt "$now" ] || next=$((now + PROBE_EVERY))
		sleep $((next - now))
	done
}

# ---- sample ------------------------------------------------------------------------------

# remote: the sampler, run by bash on the install's machine. It prints "component<TAB>figure
# <TAB>value" lines and writes nothing on the machine.
remote() {
	cat <<'REMOTE'
set -u
export LC_ALL=C
t0=$(date +%s%3N)
o() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
un() { o sample unreadable "$1"; }
# P is empty on a real machine; scripts/measure-app.sh selftest sets it to a made-up machine.
P=${MS_ROOT:-}
CG=$P${MS_CGROUP:-/sys/fs/cgroup}
LIGHT=${MS_LIGHT:-0}
S=
if [ "$(id -u)" = 0 ]; then how=root
elif [ "$MS_SUDO" != no ] && sudo -n true 2>/dev/null; then S="sudo -n"; how=sudo
else how=plain; fi
o sample access "$how"
o sample light "$LIGHT"

# The machine.
o machine boot_id "$(cut -c1-8 "$P/proc/sys/kernel/random/boot_id")"
read -r up _ <"$P/proc/uptime"; o machine uptime_s "${up%.*}"
read -r l1 l5 l15 _ <"$P/proc/loadavg"; o machine load1 "$l1"; o machine load5 "$l5"; o machine load15 "$l15"
o machine ncpu "$(getconf _NPROCESSORS_ONLN)"
awk '$1=="MemTotal:"{printf "machine\tmem_total_b\t%.0f\n",$2*1024} $1=="MemAvailable:"{printf "machine\tmem_available_b\t%.0f\n",$2*1024}' "$P/proc/meminfo"
TCK=$(getconf CLK_TCK)
# The machine's CPU, all cores, from the first line of /proc/stat: busy is everything but idle
# and iowait. The report divides the change of busy by the change of total.
awk -v tck="$TCK" '$1=="cpu"{t=0; for (i = 2; i <= 9 && i <= NF; i++) t += $i; b = t - $5 - $6
	printf "machine\tcpu_busy_usec\t%.0f\nmachine\tcpu_total_usec\t%.0f\n", b * 1e6 / tck, t * 1e6 / tck; exit}' "$P/proc/stat"

# The build's processes, found by their arguments (the units' ExecStart lines in
# scripts/home-trial/*.service; supervisors per internal/agent/sandbox/supervise.go):
# "<path>/nextgen* server|agent|gateway|supervise ...". Not agent drain, volumes or clean.
# restic, which the agent runs for a backup or a restore (internal/restic), by its name.
PROCS=$(ps -eo pid=,args= | awk '{
	n = split($2, a, "/")
	if (a[n] == "restic") { print "restic", $1, "-", "-", "-"; next }
	if (a[n] !~ /^nextgen/) next
	r = $3
	if (r == "agent") { if ($4 == "drain" || $4 == "volumes" || $4 == "clean") next }
	else if (r != "server" && r != "gateway" && r != "supervise") next
	dir = "-"; cache = "-"; vg = "-"
	for (i = 4; i <= NF; i++) {
		v = (i < NF) ? $(i + 1) : ""; if (v ~ /^--/) v = ""
		if ($i == "--dir" && v != "") dir = v
		if ($i == "--image-cache" && v != "") cache = v
		if ($i == "--volume-group" && v != "") vg = v
		if ($i ~ /^--dir=/) dir = substr($i, 7)
		if ($i ~ /^--image-cache=/) cache = substr($i, 15)
		if ($i ~ /^--volume-group=./) vg = substr($i, 16)
	}
	print r, $1, dir, cache, vg }' | sort -k1,1 -k2,2n)

# rss PID, pss PID, cpu PID: resident memory in bytes; proportional set size in bytes, each page
# shared with other processes counted as its share (smaps_rollup, root for another user's
# process; empty when it cannot be read); CPU in microseconds (utime + stime).
rss() { awk '$1=="VmRSS:"{printf "%.0f", $2*1024}' "$P/proc/$1/status" 2>/dev/null; }
pss() { $S awk '$1=="Pss:"{printf "%.0f", $2*1024; exit}' "$P/proc/$1/smaps_rollup" 2>/dev/null; }
cpu() {
	local st rest
	st=$(cat "$P/proc/$1/stat" 2>/dev/null) || return 0
	rest=${st##*) }
	set -- $rest
	echo $(( (${12} + ${13}) * 1000000 / TCK ))
}

# proc NAME PID: its identity (pid and start), CPU, resident memory and PSS, its unit's cgroup
# when it has one of its own (a nextgen-*.service), and a short hash of its executable.
proc() {
	local c=$1 pid=$2 st rest cg u sha r p
	st=$(cat "$P/proc/$pid/stat" 2>/dev/null) || return 0
	rest=${st##*) }
	set -- $rest
	o "$c" ident "$pid:${20}"
	o "$c" cpu_usec $(( (${12} + ${13}) * 1000000 / TCK ))
	r=$(rss "$pid")
	o "$c" rss_b "${r:-0}"
	p=$(pss "$pid")
	if [ -n "$p" ]; then o "$c" pss_b "$p"; else un "$c pss (smaps_rollup)"; fi
	cg=$(sed -n 's/^0:://p' "$P/proc/$pid/cgroup" 2>/dev/null)
	case $cg in
	*/nextgen*.service)
		u=${cg##*/}
		o "$c" unit "$u"
		o "$c" cg_mem_b "$(cat "$CG$cg/memory.current" 2>/dev/null || echo -)"
		o "$c" cg_cpu_usec "$(awk '$1=="usage_usec"{print $2}' "$CG$cg/cpu.stat" 2>/dev/null)"
		;;
	*) o "$c" unit shared ;;
	esac
	[ "$LIGHT" = 1 ] && return 0
	sha=$($S sha256sum "$P/proc/$pid/exe" 2>/dev/null | cut -c1-12)
	if [ -n "$sha" ]; then o "$c" exe_sha "$sha"; else un "$c executable (sha256sum /proc/PID/exe)"; fi
}

# group NAME PID...: processes counted together (the supervisors, restic): their number, the
# sums of RSS, PSS and CPU, and an identity made of their pids, so that CPU is taken between two
# samples only of the same set.
group() {
	local c=$1 n=0 r=0 p=0 u=0 ids="" x y nop=0
	shift
	for x in "$@"; do
		n=$((n + 1)); ids="$ids${ids:+,}$x"
		y=$(rss "$x"); r=$((r + ${y:-0}))
		y=$(pss "$x"); if [ -n "$y" ]; then p=$((p + y)); else nop=$((nop + 1)); fi
		y=$(cpu "$x"); u=$((u + ${y:-0}))
	done
	o "$c" count $n; o "$c" rss_b $r; o "$c" cpu_usec $u; o "$c" ident "${ids:--}"
	if [ $nop -eq 0 ]; then o "$c" pss_b $p; else un "$c pss of $nop of $n processes (smaps_rollup)"; fi
}

ns=0 na=0 ng=0
SERVERS="" AGENTS="" SUPS="" RESTICS=""
while read -r role pid dir cache vg; do
	[ -n "${role:-}" ] || continue
	case $role in
	server) ns=$((ns + 1)); c=server; [ $ns -eq 1 ] || c=server-$ns
		proc "$c" "$pid"; SERVERS="$SERVERS $c|$pid|$dir" ;;
	agent) na=$((na + 1)); c=agent; [ $na -eq 1 ] || c=agent-$na
		proc "$c" "$pid"; AGENTS="$AGENTS $c|$pid|$dir|$cache|$vg" ;;
	gateway) ng=$((ng + 1)); c=gateway; [ $ng -eq 1 ] || c=gateway-$ng
		proc "$c" "$pid" ;;
	supervise) SUPS="$SUPS $pid" ;;
	restic) RESTICS="$RESTICS $pid" ;;
	esac
done <<EOF
$PROCS
EOF
o processes server $ns; o processes agent $na; o processes gateway $ng
# shellcheck disable=SC2086
group supervisors $SUPS
# shellcheck disable=SC2086
group restic $RESTICS

# Each running instance's sandbox: its cgroup, /sys/fs/cgroup/nextgen/<execution id> for a
# session below protocol 14, or one level down in its tenant's group from 14,
# /sys/fs/cgroup/nextgen/tenant-NAME/<execution id> or /sys/fs/cgroup/nextgen/root/<execution id>
# (internal/agent/sandbox/cgroup.go; plans/two-tenants.md, N2), named by the workload in the
# agent's DIR/exec/<id>/record.json (internal/agent/state). The groups themselves are not
# executions. A cgroup with no process (an ended execution not yet cleaned up) is not running
# and is left out. The cgroup holds gVisor's own processes and the application's together.
seen=" "
ni=0
for d in "$CG"/nextgen/*/ "$CG"/nextgen/root/*/ "$CG"/nextgen/tenant-*/*/; do
	[ -d "$d" ] || continue
	id=$(basename "$d")
	case $(basename "$(dirname "$d")")/$id in nextgen/root | nextgen/tenant-*) continue ;; esac
	procs=$(cat "$d/cgroup.procs" 2>/dev/null)
	[ -n "$procs" ] || continue
	name=
	for a in $AGENTS; do
		ad=$(echo "$a" | cut -d'|' -f3)
		[ "$ad" != - ] || continue
		# The workload's name, from the assignment the record keeps; a record without one (the
		# selftest's made-up machine) gives its "instance", which on a real node is an identifier.
		name=$($S grep -o -m1 '"workload_name": *"[^"]*"' "$ad/exec/$id/record.json" 2>/dev/null | head -1 | sed 's/.*: *"//; s/"$//')
		[ -n "$name" ] || name=$($S grep -o -m1 '"instance": *"[^"]*"' "$ad/exec/$id/record.json" 2>/dev/null | head -1 | sed 's/.*: *"//; s/"$//')
		[ -z "$name" ] || break
	done
	if [ -z "$name" ]; then name=exec-$(printf '%s' "$id" | cut -c1-12); un "instance name of $name (record.json)"; fi
	case $seen in *" $name "*) name=$name~$(printf '%s' "$id" | cut -c1-8) ;; esac
	seen="$seen$name "
	ni=$((ni + 1))
	c=inst:$name
	o "$c" ident "$id"
	o "$c" cg_mem_b "$(cat "$d/memory.current" 2>/dev/null || echo -)"
	o "$c" cg_mem_peak_b "$(cat "$d/memory.peak" 2>/dev/null || echo -)"
	o "$c" cg_cpu_usec "$(awk '$1=="usage_usec"{print $2}' "$d/cpu.stat" 2>/dev/null)"
	rss=0; pt=0; np=0; nop=0
	for p in $procs; do
		r=$(rss "$p"); rss=$((rss + ${r:-0}))
		y=$(pss "$p"); if [ -n "$y" ]; then pt=$((pt + y)); else nop=$((nop + 1)); fi
		np=$((np + 1))
	done
	o "$c" rss_b $rss; o "$c" procs $np
	if [ $nop -eq 0 ]; then o "$c" pss_b $pt; else un "$c pss of $nop of $np processes (smaps_rollup)"; fi
done
o processes instances $ni

# Disk. One du, -x so that it never crosses into a volume's mount (the agent mounts volumes at
# DIR/volumes/<id>), over: each server's folder, each image cache (the pulled blobs), and each
# agent's folder without volumes/ and without the image cache. Inside the agent's folder, exec/
# holds each execution's bundle, so its unpacked root, and restic-cache/ restic's own cache
# (internal/agent/agent/backup.go); each is also counted by itself. Then the journal. A light
# sample has none of it.
MAP=
add() { MAP="$MAP$1	$2
"; }
for s in $SERVERS; do
	c=$(echo "$s" | cut -d'|' -f1); sd=$(echo "$s" | cut -d'|' -f3)
	[ "$sd" != - ] || { un "$c folder (no --dir)"; continue; }
	add "disk:$c-dir" "$sd"
done
for a in $AGENTS; do
	c=$(echo "$a" | cut -d'|' -f1); ad=$(echo "$a" | cut -d'|' -f3); ic=$(echo "$a" | cut -d'|' -f4)
	[ "$ad" != - ] || { un "$c folder (no --dir)"; continue; }
	[ "$ic" != - ] || ic=$ad/images
	add "disk:$c-image-cache" "$ic"
	kids=$($S ls -A "$ad" 2>/dev/null) || { un "$c folder listing"; continue; }
	for k in $kids; do
		[ "$k" != volumes ] || continue
		[ "$ad/$k" != "$ic" ] || continue
		add "disk:$c-dir" "$ad/$k"
		case $k in
		exec) add "disk:$c-roots" "$ad/$k" ;;
		restic-cache) add "disk:$c-restic-cache" "$ad/$k" ;;
		esac
	done
done
for j in "$P/var/log/journal" "$P/run/log/journal"; do
	if $S test -d "$j" 2>/dev/null; then add disk:journal "$j"; fi
done
if [ -n "$MAP" ] && [ "$LIGHT" != 1 ]; then
	paths=$(printf '%s' "$MAP" | cut -f2 | sort -u)
	{
		printf '%s' "$MAP" | sed 's/^/M	/'
		# Bytes allocated on the disk, not apparent sizes: each running sandbox's root holds
		# gVisor's sparse .gvisor.filestore.* file, 1 GiB apparent and a few KiB allocated, and
		# du -b counted it whole (2.75 GiB of roots against 0.6 GiB used, on a real node).
		# shellcheck disable=SC2086
		$S du -sx -B1 -- $paths 2>/dev/null | sed 's/^/D	/'
	} | awk -F'\t' '$1=="M"{items[$3]=items[$3] SUBSEP $2; want[$2]=1; next}
		$1=="D" && ($3 in items){n=split(substr(items[$3], 2), it, SUBSEP); for (k = 1; k <= n; k++) {sum[it[k]]+=$2; got[it[k]]=1}}
		END{for (i in want) if (i in got) printf "%s\tused_b\t%d\n", i, sum[i]; else printf "sample\tunreadable\t%s (du)\n", i}'
fi

# The store: its log by itself (raft/ and raft/history/, as internal/store/member/sizes.go
# counts them), its database and snapshots, and its last index from the build's own read-only
# `nextgen log verify --dir` (cmd/nextgen/log.go).
for s in $SERVERS; do
	c=$(echo "$s" | cut -d'|' -f1); pid=$(echo "$s" | cut -d'|' -f2); sd=$(echo "$s" | cut -d'|' -f3)
	[ "$sd" != - ] || continue
	sz() { $S find "$@" -maxdepth 1 -type f -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}'; }
	if $S test -d "$sd/raft" 2>/dev/null; then
		o "disk:$c-store-log" used_b "$(sz "$sd/raft" "$sd/raft/history")"
		o "disk:$c-store-db" used_b "$($S find "$sd" -maxdepth 1 -type f -name 'state.db*' -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')"
		o "disk:$c-store-snap" used_b "$(sz "$sd/snap")"
	else un "$c store log ($sd/raft)"; fi
	if [ "$MS_LOG_INDEX" = 1 ] && [ "$LIGHT" != 1 ]; then
		v=$($S "$P/proc/$pid/exe" log verify --dir "$sd" 2>/dev/null | head -1)
		idx=$(printf '%s' "$v" | sed -n 's/^log ok: indexes [0-9]*\.\.\([0-9]*\) .*/\1/p')
		if [ -n "$idx" ]; then o "store:$c" last_index "$idx"; else un "$c last index (nextgen log verify)"; fi
	fi
	o "store:$c" release "needs a token (no route without one)"
done

# Volumes: the build's own `nextgen agent volumes --volume-group VG --json` (LV size, label,
# where mounted), each mounted one's filesystem by df (statfs, no walk), and the group's
# size and free space. The build's volumes are thick logical volumes: there is no thin pool.
# A backup run's snapshot, ngsnap-<id> (internal/agent/volume/snapshot.go), stands only while
# the run reads it: the room it was given (lv_size) and what the volume's writes have used of
# it (snap_percent of lv_size), summed over the snapshots standing at the sample.
for a in $AGENTS; do
	c=$(echo "$a" | cut -d'|' -f1); pid=$(echo "$a" | cut -d'|' -f2); vg=$(echo "$a" | cut -d'|' -f5)
	[ "$vg" != - ] || { o "$c" volume_group none; continue; }
	vj=$($S "$P/proc/$pid/exe" agent volumes --volume-group "$vg" --json 2>/dev/null) || { un "$c volumes (nextgen agent volumes)"; continue; }
	printf '%s\n' "$vj" | awk -F'"' '/"lv":/{lv=$4} /"name":/{nm=$4} /"size_bytes":/{gsub(/[^0-9]/,"",$3); sz=$3}
		/"mounted":/{mt=$4} /^  }/{ if (nm == "") nm = lv; print nm "\t" sz "\t" mt; lv = nm = sz = mt = "" }' |
	while IFS='	' read -r nm sz mt; do
		o "volume:$nm" lv_size_b "$sz"
		if [ -n "$mt" ]; then
			df=$($S df -B1 --output=used,size "$mt" 2>/dev/null | tail -1)
			set -- $df
			[ $# -eq 2 ] && { o "volume:$nm" fs_used_b "$1"; o "volume:$nm" fs_size_b "$2"; }
		fi
	done
	g=$($S vgs --noheadings --units b --nosuffix -o vg_size,vg_free "$vg" 2>/dev/null)
	set -- $g
	if [ $# -eq 2 ]; then o "vg:$vg" size_b "$1"; o "vg:$vg" free_b "$2"; else un "vg $vg (vgs)"; fi
	if l=$($S lvs --noheadings --units b --nosuffix -o lv_name,lv_size,snap_percent "$vg" 2>/dev/null); then
		printf '%s\n' "$l" | awk -v vg="$vg" '$1 ~ /^ngsnap-/{n++; room += $2; if ($3 != "") used += $2 * $3 / 100}
			END{printf "vg:%s\tsnapshots\t%d\nvg:%s\tsnap_room_b\t%.0f\nvg:%s\tsnap_used_b\t%.0f\n", vg, n, vg, room, vg, used}'
	else un "snapshots of $vg (lvs)"; fi
done

set -- $(df -B1 --output=used,size / | tail -1)
o disk:root used_b "$1"; o disk:root size_b "$2"
o sample took_ms $(( $(date +%s%3N) - t0 ))
REMOTE
}

# sample_once FILE [EVERY [LIGHT]]: one sample, its lines appended to FILE with the time; 0 if
# it ran. EVERY is the seconds until the next sample (SAMPLE_EVERY), written as every_s so that
# the report knows a gap; LIGHT 1 leaves out the du, the log's index and the executable hashes.
sample_once() {
	local f=$1 every=${2:-$SAMPLE_EVERY} light=${3:-0} t tmp pid w rc
	t=$(utc)
	tmp=$OUT/tmp/sample.$$
	# shellcheck disable=SC2086
	{
		printf 'MS_SUDO=%q\nMS_LOG_INDEX=%q\nMS_LIGHT=%q\nMS_CGROUP=%q\nMS_ROOT=%q\n' "$MEASURE_SUDO" "$MEASURE_LOG_INDEX" \
			"$light" "$MEASURE_CGROUP" "$MEASURE_FAKE_ROOT"
		remote
	} | $MEASURE_SSH bash -s >"$tmp" 2>"$tmp.err" &
	pid=$!
	# The watchdog: its sleep is ended with it, so that no sleep outlives a sample.
	(
		s=
		trap 'kill $s 2>/dev/null; exit 0' TERM
		sleep "$SAMPLE_TIMEOUT" &
		s=$!
		wait "$s"
		kill "$pid" 2>/dev/null
	) &
	w=$!
	wait "$pid"
	rc=$?
	kill "$w" 2>/dev/null
	wait "$w" 2>/dev/null
	{
		printf '%s\tsample\tevery_s\t%s\n' "$t" "$every"
		awk -F'\t' -v t="$t" 'NF == 3 { print t "\t" $0 }' "$tmp"
		[ "$rc" -eq 0 ] || printf '%s\tsample\terror\texit %s: %s\n' "$t" "$rc" "$(head -c 160 "$tmp.err" | tr '\t\n' '  ')"
	} >>"$f"
	rm -f "$tmp" "$tmp.err"
	return "$rc"
}

# notes_size: the bytes of interventions.tsv, which every note makes larger.
notes_size() {
	if [ -f "$OUT/interventions.tsv" ]; then wc -c <"$OUT/interventions.tsv" | tr -d ' '; else echo 0; fi
}

# sample [--once]: every SAMPLE_EVERY s; from a note until SAMPLE_DENSE_FOR s after it, every
# SAMPLE_DENSE_EVERY s, light. A note is seen within SAMPLE_DENSE_EVERY s, and the sample after
# it is taken at once.
sample() {
	local once=0 next now every light seen cur dense_until=0
	[ "${1:-}" != --once ] || once=1
	[ -n "${MEASURE_SSH:-}" ] || die "MEASURE_SSH is not set"
	if [ $once = 1 ]; then
		sample_once "$OUT/sample.tsv"
		return
	fi
	keepawake
	echo "measure.sh sample: every $SAMPLE_EVERY s into $OUT/sample.tsv; every $SAMPLE_DENSE_EVERY s for $SAMPLE_DENSE_FOR s after a note"
	seen=$(notes_size)
	next=$(date +%s)
	while :; do
		now=$(date +%s)
		cur=$(notes_size)
		if [ "$cur" != "$seen" ]; then
			seen=$cur
			dense_until=$((now + SAMPLE_DENSE_FOR))
		fi
		if [ "$now" -lt "$dense_until" ]; then every=$SAMPLE_DENSE_EVERY light=1; else every=$SAMPLE_EVERY light=0; fi
		sample_once "$OUT/sample.tsv" "$every" "$light"
		next=$((next + every))
		now=$(date +%s)
		[ "$next" -gt "$now" ] || next=$((now + every))
		# Sleep to the next sample, looking for a new note every SAMPLE_DENSE_EVERY s.
		while [ "$now" -lt "$next" ]; do
			if [ "$SAMPLE_DENSE_FOR" -gt 0 ] && [ "$(notes_size)" != "$seen" ]; then
				next=$now
				break
			fi
			if [ $((next - now)) -lt "$SAMPLE_DENSE_EVERY" ]; then sleep $((next - now)); else sleep "$SAMPLE_DENSE_EVERY"; fi
			now=$(date +%s)
		done
	done
}

# ---- note, report, start, stop, status ----------------------------------------------------

note() {
	[ $# -ge 1 ] && [ -n "$1" ] || die 'usage: measure.sh note "TEXT"'
	printf '%s\t%s\n' "$(utc)" "$(printf '%s' "$*" | tr '\t\n' '  ')" >>"$OUT/interventions.tsv"
	echo "noted"
}

report() {
	command -v python3 >/dev/null 2>&1 || die "the report needs python3"
	python3 -I "$SCRIPTS/measure_report.py" --out "$OUT" --idle-guard "$MEASURE_IDLE_GUARD" "$@"
}

alive() { [ -f "$OUT/$1.pid" ] && kill -0 "$(cat "$OUT/$1.pid")" 2>/dev/null; }

start() {
	local cf=()
	[ -z "$CONF" ] || cf=(-c "$CONF")
	alive probe || alive sample && die "already running (measure.sh status); stop it first"
	targets >/dev/null || exit 1
	nohup bash "$SELF" ${cf[@]+"${cf[@]}"} probe >>"$OUT/probe.log" 2>&1 &
	echo $! >"$OUT/probe.pid"
	if [ -n "${MEASURE_SSH:-}" ]; then
		nohup bash "$SELF" ${cf[@]+"${cf[@]}"} sample >>"$OUT/sample.log" 2>&1 &
		echo $! >"$OUT/sample.pid"
	else
		echo "MEASURE_SSH is not set: the sampler is not started"
	fi
	sleep 1
	status
}

stop() {
	local n
	for n in probe sample; do
		if alive $n; then
			kill "$(cat "$OUT/$n.pid")" && echo "$n stopped"
		fi
		rm -f "$OUT/$n.pid"
	done
}

status() {
	local n
	echo "output folder: $OUT"
	for n in probe sample; do
		if alive $n; then echo "$n: running, pid $(cat "$OUT/$n.pid")"; else echo "$n: not running"; fi
		[ -s "$OUT/$n.tsv" ] && echo "  $(wc -l <"$OUT/$n.tsv" | tr -d ' ') lines, the last at $(tail -1 "$OUT/$n.tsv" | cut -f1)"
	done
	[ -s "$OUT/interventions.tsv" ] && echo "notes: $(wc -l <"$OUT/interventions.tsv" | tr -d ' ')"
	return 0
}

# selftest: the prober and the report against a local web server on the laptop, in a folder of
# its own under TMPDIR: one outage of about 8 s, one gap of about 8 s that is not an outage,
# and a body without the expected text that is never ok. About 40 s.
selftest() {
	local d port srv n=0 out
	command -v python3 >/dev/null 2>&1 || die "selftest needs python3"
	d=$(mktemp -d "${TMPDIR:-/tmp}/measure-selftest.XXXXXX") || die "no temporary folder"
	port=$((20000 + RANDOM % 40000))
	mkdir "$d/www" && echo 'hello measure' >"$d/www/index.html"
	printf 'page http://127.0.0.1:%s/ 200 hello measure\nwrongtext http://127.0.0.1:%s/ 200 not-in-the-body\n' "$port" "$port" >"$d/targets.tsv"
	web() {
		python3 -m http.server "$port" --bind 127.0.0.1 --directory "$d/www" >/dev/null 2>&1 &
		srv=$!
	}
	run() { env -u MEASURE_SSH MEASURE_OUT="$d" MEASURE_TARGETS="$d/targets.tsv" PROBE_EVERY=2 PROBE_TIMEOUT=1 bash "$SELF" "$@"; }
	trap 'run stop >/dev/null 2>&1; kill $srv 2>/dev/null' EXIT
	web
	sleep 1
	run start >/dev/null || die "selftest: the prober did not start"
	run start >/dev/null 2>&1 && { echo "FAIL: a second start was not refused"; n=$((n + 1)); }
	sleep 6
	kill "$srv"
	sleep 8
	web
	sleep 6
	run stop >/dev/null
	sleep 8
	run start >/dev/null
	sleep 6
	run stop >/dev/null
	kill "$srv"
	out=$(run report)
	echo "$out" | sed -n '1,/^RESOURCES/p' | sed '$d'
	ck() {
		if echo "$out" | grep -qE -- "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; n=$((n + 1)); fi
	}
	ck "page: one outage" '^  page: [0-9]+ requests, [0-9]+ ok \([0-9.]+%\), 1 outage\(s\)$'
	ck "page: the outage lasts about 8 s" '^    [0-9-]+ [0-9:]+Z  ([6-9]|1[0-2]) s  \(first failure curl:7\)$'
	ck "a body without the text is never ok" '^  wrongtext: [0-9]+ requests, 0 ok '
	ck "one gap of about 8 s, not an outage" '^  gaps with no samples \(not outages\): 1$'
	if [ $n -eq 0 ]; then
		rm -rf "$d"
		echo "measure selftest: PASS"
	else
		echo "measure selftest: FAIL ($n); files kept in $d"
		return 1
	fi
}

case $VERB in
selftest) selftest ;;
probe) probe ;;
sample) sample "$@" ;;
note) note "$@" ;;
report) report "$@" ;;
start) start ;;
stop) stop ;;
status) status ;;
*) die "unknown verb $VERB (probe, sample, note, report, start, stop, status, selftest)" ;;
esac
