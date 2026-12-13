#!/usr/bin/env bash
# x7: can the node take LVM snapshots of two (or four) mounted volumes at one instant by freezing
# every filesystem with fsfreeze, taking each snapshot with the agent's own lvcreate, and thawing?
# What does it cost a writer? (plans/release-13.md, decisions 2 and 3, slice T2.)
#
# Run it on the machine itself, as root, with the volume group's name and the empty data disk:
#
#   run.sh setup   VG DEV        the group as install --data makes it, and four volumes a, b, c, d
#                                as the agent makes them (lvcreate, mkfs, mount options), 1 GiB each
#   run.sh frozen  VG DEV        run 1: nothing writing; freeze a and b, the agent's snapshot of each,
#                                thaw; every command's output and milliseconds
#   run.sh instant VG DEV [N]    run 2 and 3: a writer appends a counter to a then b, fsync after each;
#                                freeze both, snapshot both, thaw; read the last whole counter in each
#                                snapshot. N runs (default 20)
#   run.sh control VG DEV [N]    the same with no freeze: snapshot a, then b
#   run.sh four    VG DEV [N]    run 3: the frozen run over a, b, c, d (default once)
#   run.sh kill    VG DEV        run 4: the frozen run killed with kill -9 between the snapshots and
#                                the thaw; then "thaw every volume it holds"; then thaw a thawed one
#   run.sh fail    VG DEV        a snapshot that fails while both volumes are frozen, twice
#   run.sh thaw    VG DEV        fsfreeze -u of every mounted ngv-* volume of VG, with each output
#   run.sh bind    VG DEV [N]    run 5: run 2 with the writer writing through bind mounts of the
#                                volumes' data folders, as a sandbox's bind of a volume does
#   run.sh clean   VG DEV        unmount and remove everything setup made, and wipe DEV's LVM label
#
# Every freeze is guarded: a watchdog thaws every frozen volume after X7_WATCHDOG seconds (default 10)
# whatever the run is doing. The script's state is under X7_ROOT (default /var/lib/x7).
set -uo pipefail

cmd=${1:-} VG=${2:-} DEV=${3:-} N=${4:-}
[ -n "$cmd" ] && [ -n "$VG" ] && [ -n "$DEV" ] || {
	sed -n '2,25p' "$0"
	exit 2
}
[ "$(id -u)" = 0 ] || {
	echo "run as root" >&2
	exit 2
}
ROOT=${X7_ROOT:-/var/lib/x7}
WD=${X7_WATCHDOG:-10}
SIZE=1073741824 # each volume, bytes
# The agent's mount options (internal/agent/volume/volume.go, MountOptions) and the snapshot's
# (snapshot.go, MountRO).
MOPTS=rw,nodev,nosuid,noatime,data=ordered,barrier=1,errors=remount-ro
SOPTS=ro,nodev,nosuid,noexec,noatime

us() { echo "${EPOCHREALTIME/./}"; } # wall clock, microseconds, no fork
ms() { echo "$((($2 - $1) / 1000)).$(printf '%03d' $(((($2 - $1) % 1000))))"; }
mnt() { echo "$ROOT/vol/$1"; }
lv() { echo "$VG/ngv-$1"; }

# snapneed: the agent's SnapNeed: a tenth of the size, at least 64 MiB, rounded up to 4 MiB.
snapneed() {
	local n=$((SIZE / 10)) e=$((4 << 20))
	[ $n -lt $((64 << 20)) ] && n=$((64 << 20))
	echo $(((n + e - 1) / e * e))
}

# snap ID: the agent's snapshot command (internal/agent/volume/snapshot.go, Snapshot), timed.
snap() {
	local t0 t1 out rc
	t0=$(us)
	out=$(lvcreate -q -y --snapshot -L "$(snapneed)b" -n "ngsnap-$1" "$(lv "$1")" 2>&1)
	rc=$?
	t1=$(us)
	echo "  lvcreate --snapshot $(lv "$1"): exit $rc in $(ms "$t0" "$t1") ms; output: ${out:-(none)}"
	return $rc
}

# watchdog ID...: thaw each after WD seconds, in the background. Its pid is in $wdpid.
watchdog() {
	(
		sleep "$WD"
		for i in "$@"; do
			echo "  WATCHDOG: thawing $(mnt "$i") after $WD s: $(fsfreeze -u "$(mnt "$i")" 2>&1; echo "exit $?")"
		done
	) &
	wdpid=$!
}
unwatch() { kill "$wdpid" 2>/dev/null; wait "$wdpid" 2>/dev/null; }

# The writer: append "counter wall-clock-ns" to each file in turn, fsync after each write, as fast as
# it goes, until killed.
WRITER='
import os, sys, time
fds = [os.open(p, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644) for p in sys.argv[1:]]
i = 0
while True:
    i += 1
    for fd in fds:
        os.write(fd, b"%d %d\n" % (i, time.time_ns()))
        os.fsync(fd)
'

# The reader: the last whole line of each snapshot copy, and the writer's longest gap from the live
# files. Arguments: label, freeze start, thaw end (us, or 0), then pairs of live file and snapshot copy.
READER='
import sys
label, f0, f1 = sys.argv[1], int(sys.argv[2]) * 1000, int(sys.argv[3]) * 1000
args = sys.argv[4:]
lasts, events = [], []
for live, copy in zip(args[0::2], args[1::2]):
    whole = open(copy, "rb").read().split(b"\n")[:-1]
    c, t = (int(x) for x in whole[-1].split())
    lasts.append((c, t))
    for ln in open(live, "rb").read().split(b"\n")[:-1]:
        events.append(int(ln.split()[1]))
events.sort()
gaps = [(b - a, a) for a, b in zip(events, events[1:])]
g, at = max(gaps)
span = (events[-1] - events[0]) / 1e9
counters = [c for c, _ in lasts]
d_lines = counters[0] - counters[-1]
d_ms = (lasts[-1][1] - lasts[0][1]) / 1e6
frz = "%.1f" % ((f1 - f0) / 1e6) if f0 else "-"
inside = "yes" if f0 and at >= f0 - 5e6 and at <= f1 else ("-" if not f0 else "no")
print("RESULT %s counters=%s first_minus_last=%d last_line_ms_apart=%.1f freeze_ms=%s longest_gap_ms=%.1f gap_starts_in_freeze=%s writes_per_s=%.0f"
      % (label, ",".join(map(str, counters)), d_lines, d_ms, frz, g / 1e6, inside, len(events) / span))
'

# one MODE LABEL ID...: one run. MODE freeze or plain. X7_VIA=bind writes through bind mounts.
one() {
	local mode=$1 label=$2 i t0 f0=0 f1=0 wpid pairs=() files=()
	shift 2
	for i in "$@"; do
		local dir; dir=$(mnt "$i")/data
		if [ "${X7_VIA:-}" = bind ]; then
			mkdir -p "$ROOT/bind/$i"
			mountpoint -q "$ROOT/bind/$i" || mount --bind "$dir" "$ROOT/bind/$i"
			dir=$ROOT/bind/$i
		fi
		rm -f "$dir/counter"
		files+=("$dir/counter")
	done
	python3 -c "$WRITER" "${files[@]}" &
	wpid=$!
	sleep 1
	echo "run $label ($mode, $*):"
	t0=$(us) # the stated time is read before the first freeze
	if [ "$mode" = freeze ]; then
		watchdog "$@"
		f0=$(us)
		for i in "$@"; do fsfreeze -f "$(mnt "$i")" || echo "  fsfreeze -f $(mnt "$i") failed"; done
		local fz; fz=$(us)
		for i in "$@"; do snap "$i"; done
		local th; th=$(us)
		for i in "$@"; do fsfreeze -u "$(mnt "$i")" || echo "  fsfreeze -u $(mnt "$i") failed"; done
		f1=$(us)
		unwatch
		echo "  freezes $(ms "$f0" "$fz") ms, snapshots $(ms "$fz" "$th") ms, thaws $(ms "$th" "$f1") ms"
	else
		for i in "$@"; do snap "$i"; done
	fi
	sleep 1
	kill "$wpid"
	wait "$wpid" 2>/dev/null
	udevadm settle --timeout=5
	for i in "$@"; do
		mkdir -p "$ROOT/snap/$i"
		mount -t ext4 -o "$SOPTS" "/dev/$VG/ngsnap-$i" "$ROOT/snap/$i" || echo "  mounting the snapshot of $i failed"
		pairs+=("$(mnt "$i")/data/counter" "$ROOT/snap/$i/data/counter")
	done
	python3 -c "$READER" "$label" "$f0" "$f1" "${pairs[@]}"
	for i in "$@"; do
		umount "$ROOT/snap/$i"
		lvremove -q -y "$VG/ngsnap-$i" >/dev/null || echo "  lvremove of the snapshot of $i failed"
	done
	[ "${X7_VIA:-}" = bind ] && for i in "$@"; do umount "$ROOT/bind/$i"; done
	return 0
}

thaw_all() { # the first step of a run after a kill: thaw every volume of the group that is mounted
	local m
	for m in $(findmnt -rn -o TARGET | grep "^$ROOT/vol/"); do
		echo "  fsfreeze -u $m: $(fsfreeze -u "$m" 2>&1; echo "exit $?")"
	done
}

# size_of ID: the size in bytes of the live counter file of ID (read with stat: no read of a
# frozen file is needed, and stat does not block on a frozen filesystem).
size_of() { stat -c %s "$(mnt "$1")/data/counter"; }

case $cmd in
setup)
	[ -z "$(blkid -p "$DEV" 2>/dev/null)" ] || {
		echo "$DEV is not empty: blkid sees $(blkid -p "$DEV")" >&2
		exit 1
	}
	# install --data's commands (scripts/first/install)
	pvcreate -qq "$DEV" && vgcreate -qq --addtag "$VG.install" "$VG" "$DEV" || exit 1
	for i in a b c d; do
		# the agent's commands (internal/agent/volume/volume.go: Ensure, then Mount)
		lvcreate -q -y --type linear -L "${SIZE}b" -n "ngv-$i" "$VG" || exit 1
		udevadm settle --timeout=5
		mkfs.ext4 -q -m 0 "/dev/$VG/ngv-$i" || exit 1
		mkdir -p "$(mnt "$i")" && mount -t ext4 -o "$MOPTS" "/dev/$VG/ngv-$i" "$(mnt "$i")" || exit 1
		mkdir -p "$(mnt "$i")/data"
	done
	vgs "$VG"
	lvs "$VG"
	findmnt -rn -o TARGET,SOURCE,OPTIONS | grep "$ROOT/vol/"
	;;
frozen)
	watchdog a b
	f0=$(us)
	for i in a b; do
		t=$(us)
		out=$(fsfreeze -f "$(mnt "$i")" 2>&1)
		echo "  fsfreeze -f $(mnt "$i"): exit $? in $(ms "$t" "$(us)") ms; output: ${out:-(none)}"
	done
	for i in a b; do snap "$i"; done
	for i in a b; do
		t=$(us)
		out=$(fsfreeze -u "$(mnt "$i")" 2>&1)
		echo "  fsfreeze -u $(mnt "$i"): exit $? in $(ms "$t" "$(us)") ms; output: ${out:-(none)}"
	done
	f1=$(us)
	unwatch
	echo "  first freeze begun to last thaw done: $(ms "$f0" "$f1") ms"
	lvs "$VG"
	udevadm settle --timeout=5
	for i in a b; do
		mkdir -p "$ROOT/snap/$i"
		out=$(mount -t ext4 -o "$SOPTS" "/dev/$VG/ngsnap-$i" "$ROOT/snap/$i" 2>&1)
		echo "  mount of the snapshot of $i: exit $?; ${out:-(none)}; $(ls "$ROOT/snap/$i" | tr '\n' ' ')"
		umount "$ROOT/snap/$i"
		lvremove -q -y "$VG/ngsnap-$i" >/dev/null
	done
	;;
instant) for r in $(seq 1 "${N:-20}"); do one freeze "i$r" a b; done ;;
control) for r in $(seq 1 "${N:-20}"); do one plain "c$r" a b; done ;;
four) for r in $(seq 1 "${N:-1}"); do one freeze "f$r" a b c d; done ;;
bind) for r in $(seq 1 "${N:-5}"); do X7_VIA=bind one freeze "b$r" a b; done ;;
_hold)
	# the frozen run's first half, in its own process group, with its own watchdog child: it freezes,
	# takes the snapshots and then waits where the thaw would come. The caller kills the whole group.
	watchdog a b
	for i in a b; do fsfreeze -f "$(mnt "$i")"; done
	for i in a b; do snap "$i"; done
	echo "  held: frozen, snapshots taken, the thaw not yet run"
	sleep 600
	;;
kill)
	for i in a b; do rm -f "$(mnt "$i")/data/counter"; done
	python3 -c "$WRITER" "$(mnt a)/data/counter" "$(mnt b)/data/counter" &
	wpid=$!
	sleep 1
	setsid bash "$0" _hold "$VG" "$DEV" &
	sleep 3
	pg=$(ps -o pgid= -p $! | tr -d ' ')
	echo "  kill -9 of the process group $pg (the run's shell and its watchdog): $(ps -o pid=,comm= -g "$pg" | tr '\n' ' ')"
	kill -9 -- "-$pg"
	k=$(us)
	s0=$(size_of a)
	sleep 15
	s1=$(size_of a)
	echo "  15 s after the kill, past the watchdog's $WD s: the writer's file on a grew $((s1 - s0)) bytes"
	touch "$(mnt a)/data/probe" &
	tp=$!
	sleep 2
	kill -0 "$tp" 2>/dev/null && echo "  a touch from a new process: still blocked after 2 s, so a is frozen" || echo "  a touch from a new process: done"
	echo "  the next run's first step, thaw every volume it holds:"
	thaw_all
	t=$(us)
	sleep 2
	s2=$(size_of a)
	echo "  2 s after the thaw: the writer's file on a grew $((s2 - s1)) bytes; frozen for $(ms "$k" "$t") ms after the kill"
	wait "$tp"
	echo "  the blocked touch finished after the thaw"
	echo "  snapshots the killed run left: $(lvs --noheadings -o lv_name "$VG" | grep ngsnap- | tr -d ' ' | tr '\n' ' ')"
	for i in a b; do lvremove -q -y "$VG/ngsnap-$i" >/dev/null 2>&1; done
	echo "  and thaw again, on volumes that are not frozen:"
	thaw_all
	kill "$wpid"
	wait "$wpid" 2>/dev/null
	rm -f "$(mnt a)/data/probe"
	python3 -c '
import sys
ev = sorted(int(l.split()[1]) for p in sys.argv[1:] for l in open(p, "rb").read().split(b"\n")[:-1])
print("  the writer resumed: %d lines in all, its longest gap %.0f ms" % (len(ev), max(b - a for a, b in zip(ev, ev[1:])) / 1e6))
' "$(mnt a)/data/counter" "$(mnt b)/data/counter"
	;;
fail)
	# a snapshot that fails under the freeze: a's snapshot name already taken, and no room left in
	# the group for b's (a filler takes every free extent); each fails, the thaw still runs. (A
	# larger -L is no way to ask for too much: lvcreate cuts a snapshot down to its origin's size.)
	lvcreate -q -y --snapshot -L "$(snapneed)b" -n ngsnap-a "$(lv a)" >/dev/null
	lvcreate -q -y -l 100%FREE -n x7fill "$VG" >/dev/null
	watchdog a b
	f0=$(us)
	for i in a b; do fsfreeze -f "$(mnt "$i")"; done
	snap a
	snap b
	for i in a b; do fsfreeze -u "$(mnt "$i")"; done
	f1=$(us)
	unwatch
	echo "  first freeze begun to last thaw done: $(ms "$f0" "$f1") ms"
	lvremove -q -y "$VG/ngsnap-a" "$VG/x7fill" >/dev/null
	lvs --noheadings -o lv_name "$VG" | grep -q ngsnap-b && lvremove -q -y "$VG/ngsnap-b" >/dev/null
	;;
thaw) thaw_all ;;
clean)
	thaw_all >/dev/null
	for m in $(findmnt -rn -o TARGET | grep "^$ROOT/" | sort -r); do umount "$m"; done
	vgremove -q -y "$VG" && pvremove -q -y "$DEV"
	rm -rf "$ROOT"
	;;
*)
	sed -n '2,25p' "$0"
	exit 2
	;;
esac
