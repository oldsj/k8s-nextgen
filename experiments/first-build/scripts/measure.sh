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
#   MEASURE_LOG_INDEX   1 (default) runs the server's own `nextgen log verify --dir` read-only for
#                       the store's last index; 0 leaves it out (it reads the whole kept log)
#   MEASURE_IDLE_GUARD  seconds after a note during which samples are not idle (900)
#
# What it does to the target: probe sends GET only, never follows a redirect (a 302 is
# recorded as 302), and writes nothing there. sample runs one shell per sample on the machine
# that only reads: /proc, cgroup files, ps, df, one du (-x, never into a volume's mount), find
# with -maxdepth 1, sha256sum of each process's executable, and the build's own read-only
# commands `nextgen agent volumes --json` and `nextgen log verify`. It writes no file there.
#
# Files in MEASURE_OUT (all TSV, UTC times):
#   probe.tsv          time, label, status (an HTTP code, curl:N for curl's error N, CODE:body
#                      when the body lacks the text), seconds, ok|fail. Each round starts with
#                      a heartbeat line (label "-", status "heartbeat", seconds = PROBE_EVERY),
#                      so the report tells "no samples" (a gap) from "down" (failures).
#   sample.tsv         time, component, figure, value: one line per figure.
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
MEASURE_SUDO=${MEASURE_SUDO:-auto}
MEASURE_LOG_INDEX=${MEASURE_LOG_INDEX:-1}
MEASURE_IDLE_GUARD=${MEASURE_IDLE_GUARD:-900}
for v in PROBE_EVERY PROBE_TIMEOUT SAMPLE_EVERY SAMPLE_TIMEOUT MEASURE_IDLE_GUARD; do
	x=${!v}
	case $x in '' | *[!0-9]*) die "$v must be a whole number of seconds, not '$x'" ;; esac
done
[ "$PROBE_EVERY" -ge 2 ] || die "PROBE_EVERY must be at least 2"
[ "$PROBE_TIMEOUT" -lt "$PROBE_EVERY" ] || PROBE_TIMEOUT=$((PROBE_EVERY - 1))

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
S=
if [ "$(id -u)" = 0 ]; then how=root
elif [ "$MS_SUDO" != no ] && sudo -n true 2>/dev/null; then S="sudo -n"; how=sudo
else how=plain; fi
o sample access "$how"

# The machine.
o machine boot_id "$(cut -c1-8 /proc/sys/kernel/random/boot_id)"
read -r up _ </proc/uptime; o machine uptime_s "${up%.*}"
read -r l1 l5 l15 _ </proc/loadavg; o machine load1 "$l1"; o machine load5 "$l5"; o machine load15 "$l15"
o machine ncpu "$(getconf _NPROCESSORS_ONLN)"
awk '$1=="MemTotal:"{printf "machine\tmem_total_b\t%.0f\n",$2*1024} $1=="MemAvailable:"{printf "machine\tmem_available_b\t%.0f\n",$2*1024}' /proc/meminfo
TCK=$(getconf CLK_TCK)

# The build's processes, found by their arguments (the units' ExecStart lines in
# scripts/home-trial/*.service; supervisors per internal/agent/sandbox/supervise.go):
# "<path>/nextgen* server|agent|gateway|supervise ...". Not agent drain, volumes or clean.
PROCS=$(ps -eo pid=,args= | awk '{
	n = split($2, a, "/"); if (a[n] !~ /^nextgen/) next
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

# proc NAME PID: its identity (pid and start), CPU, resident memory, its unit's cgroup when it
# has one of its own (a nextgen-*.service), and a short hash of its executable.
proc() {
	local c=$1 pid=$2 st rest cg u sha rss
	st=$(cat "/proc/$pid/stat" 2>/dev/null) || return 0
	rest=${st##*) }
	set -- $rest
	o "$c" ident "$pid:${20}"
	o "$c" cpu_usec $(( (${12} + ${13}) * 1000000 / TCK ))
	rss=$(awk '$1=="VmRSS:"{printf "%.0f", $2*1024}' "/proc/$pid/status" 2>/dev/null)
	o "$c" rss_b "${rss:-0}"
	cg=$(sed -n 's/^0:://p' "/proc/$pid/cgroup" 2>/dev/null)
	case $cg in
	*/nextgen*.service)
		u=${cg##*/}
		o "$c" unit "$u"
		o "$c" cg_mem_b "$(cat "/sys/fs/cgroup$cg/memory.current" 2>/dev/null || echo -)"
		o "$c" cg_cpu_usec "$(awk '$1=="usage_usec"{print $2}' "/sys/fs/cgroup$cg/cpu.stat" 2>/dev/null)"
		;;
	*) o "$c" unit shared ;;
	esac
	sha=$($S sha256sum "/proc/$pid/exe" 2>/dev/null | cut -c1-12)
	if [ -n "$sha" ]; then o "$c" exe_sha "$sha"; else un "$c executable (sha256sum /proc/PID/exe)"; fi
}

ns=0 na=0 ng=0 nsup=0 suprss=0
SERVERS="" AGENTS=""
while read -r role pid dir cache vg; do
	[ -n "${role:-}" ] || continue
	case $role in
	server) ns=$((ns + 1)); c=server; [ $ns -eq 1 ] || c=server-$ns
		proc "$c" "$pid"; SERVERS="$SERVERS $c|$pid|$dir" ;;
	agent) na=$((na + 1)); c=agent; [ $na -eq 1 ] || c=agent-$na
		proc "$c" "$pid"; AGENTS="$AGENTS $c|$pid|$dir|$cache|$vg" ;;
	gateway) ng=$((ng + 1)); c=gateway; [ $ng -eq 1 ] || c=gateway-$ng
		proc "$c" "$pid" ;;
	supervise) nsup=$((nsup + 1))
		r=$(awk '$1=="VmRSS:"{printf "%.0f", $2*1024}' "/proc/$pid/status" 2>/dev/null)
		suprss=$((suprss + ${r:-0})) ;;
	esac
done <<EOF
$PROCS
EOF
o processes server $ns; o processes agent $na; o processes gateway $ng
o supervisors count $nsup; o supervisors rss_b $suprss

# Each running instance's sandbox: its cgroup, /sys/fs/cgroup/nextgen/<execution id> for a
# session below protocol 14, or one level down in its tenant's group from 14,
# /sys/fs/cgroup/nextgen/tenant-NAME/<execution id> or /sys/fs/cgroup/nextgen/root/<execution id>
# (internal/agent/sandbox/cgroup.go; plans/two-tenants.md, N2), named by the instance in the
# agent's DIR/exec/<id>/record.json (internal/agent/state). The groups themselves are not
# executions. A cgroup with no process (an ended execution not yet cleaned up) is not running
# and is left out.
seen=" "
for d in /sys/fs/cgroup/nextgen/*/ /sys/fs/cgroup/nextgen/root/*/ /sys/fs/cgroup/nextgen/tenant-*/*/; do
	[ -d "$d" ] || continue
	id=$(basename "$d")
	case $(basename "$(dirname "$d")")/$id in nextgen/root | nextgen/tenant-*) continue ;; esac
	procs=$(cat "$d/cgroup.procs" 2>/dev/null)
	[ -n "$procs" ] || continue
	name=
	for a in $AGENTS; do
		ad=$(echo "$a" | cut -d'|' -f3)
		[ "$ad" != - ] || continue
		name=$($S grep -o -m1 '"instance": *"[^"]*"' "$ad/exec/$id/record.json" 2>/dev/null | head -1 | sed 's/.*: *"//; s/"$//')
		[ -z "$name" ] || break
	done
	if [ -z "$name" ]; then name=exec-$(printf '%s' "$id" | cut -c1-12); un "instance name of $name (record.json)"; fi
	case $seen in *" $name "*) name=$name~$(printf '%s' "$id" | cut -c1-8) ;; esac
	seen="$seen$name "
	c=inst:$name
	o "$c" ident "$id"
	o "$c" cg_mem_b "$(cat "$d/memory.current" 2>/dev/null || echo -)"
	o "$c" cg_mem_peak_b "$(cat "$d/memory.peak" 2>/dev/null || echo -)"
	o "$c" cg_cpu_usec "$(awk '$1=="usage_usec"{print $2}' "$d/cpu.stat" 2>/dev/null)"
	rss=0; np=0
	for p in $procs; do
		r=$(awk '$1=="VmRSS:"{printf "%.0f", $2*1024}' "/proc/$p/status" 2>/dev/null)
		rss=$((rss + ${r:-0})); np=$((np + 1))
	done
	o "$c" rss_b $rss; o "$c" procs $np
done

# Disk. One du, -x so that it never crosses into a volume's mount (the agent mounts volumes at
# DIR/volumes/<id>), over: each server's folder, each image cache, and each agent's folder
# without volumes/ and without the image cache.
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
	done
done
if [ -n "$MAP" ]; then
	paths=$(printf '%s' "$MAP" | cut -f2)
	{
		printf '%s' "$MAP" | sed 's/^/M	/'
		# shellcheck disable=SC2086
		$S du -sbx -- $paths 2>/dev/null | sed 's/^/D	/'
	} | awk -F'\t' '$1=="M"{item[$3]=$2; want[$2]=1; next}
		$1=="D" && ($3 in item){sum[item[$3]]+=$2; got[item[$3]]=1}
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
	if [ "$MS_LOG_INDEX" = 1 ]; then
		v=$($S "/proc/$pid/exe" log verify --dir "$sd" 2>/dev/null | head -1)
		idx=$(printf '%s' "$v" | sed -n 's/^log ok: indexes [0-9]*\.\.\([0-9]*\) .*/\1/p')
		if [ -n "$idx" ]; then o "store:$c" last_index "$idx"; else un "$c last index (nextgen log verify)"; fi
	fi
	o "store:$c" release "needs a token (no route without one)"
done

# Volumes: the build's own `nextgen agent volumes --volume-group VG --json` (LV size, label,
# where mounted), each mounted one's filesystem by df (statfs, no walk), and the group's
# size and free space. The build's volumes are thick logical volumes: there is no thin pool.
for a in $AGENTS; do
	c=$(echo "$a" | cut -d'|' -f1); pid=$(echo "$a" | cut -d'|' -f2); vg=$(echo "$a" | cut -d'|' -f5)
	[ "$vg" != - ] || { o "$c" volume_group none; continue; }
	vj=$($S "/proc/$pid/exe" agent volumes --volume-group "$vg" --json 2>/dev/null) || { un "$c volumes (nextgen agent volumes)"; continue; }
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
done

set -- $(df -B1 --output=used,size / | tail -1)
o disk:root used_b "$1"; o disk:root size_b "$2"
o sample took_ms $(( $(date +%s%3N) - t0 ))
REMOTE
}

# sample_once FILE: one sample, its lines appended to FILE with the time; 0 if it ran.
sample_once() {
	local f=$1 t tmp pid w rc
	t=$(utc)
	tmp=$OUT/tmp/sample.$$
	# shellcheck disable=SC2086
	{
		printf 'MS_SUDO=%q\nMS_LOG_INDEX=%q\n' "$MEASURE_SUDO" "$MEASURE_LOG_INDEX"
		remote
	} | $MEASURE_SSH bash -s >"$tmp" 2>"$tmp.err" &
	pid=$!
	(
		sleep "$SAMPLE_TIMEOUT"
		kill "$pid" 2>/dev/null
	) &
	w=$!
	wait "$pid"
	rc=$?
	kill "$w" 2>/dev/null
	wait "$w" 2>/dev/null
	{
		printf '%s\tsample\tevery_s\t%s\n' "$t" "$SAMPLE_EVERY"
		awk -F'\t' -v t="$t" 'NF == 3 { print t "\t" $0 }' "$tmp"
		[ "$rc" -eq 0 ] || printf '%s\tsample\terror\texit %s: %s\n' "$t" "$rc" "$(head -c 160 "$tmp.err" | tr '\t\n' '  ')"
	} >>"$f"
	rm -f "$tmp" "$tmp.err"
	return "$rc"
}

sample() {
	local once=0 next now
	[ "${1:-}" != --once ] || once=1
	[ -n "${MEASURE_SSH:-}" ] || die "MEASURE_SSH is not set"
	if [ $once = 1 ]; then
		sample_once "$OUT/sample.tsv"
		return
	fi
	keepawake
	echo "measure.sh sample: every $SAMPLE_EVERY s into $OUT/sample.tsv"
	next=$(date +%s)
	while :; do
		sample_once "$OUT/sample.tsv"
		next=$((next + SAMPLE_EVERY))
		now=$(date +%s)
		[ "$next" -gt "$now" ] || next=$((now + SAMPLE_EVERY))
		sleep $((next - now))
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
