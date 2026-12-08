#!/usr/bin/env bash
# In the pod, under the lock: calibration gates G1 to G5 (PLAN.md, "Calibration gate").
# Writes /work/results/calibration/*.txt and floor_ms.
set -uo pipefail
REV=${REV:?}
B=/work/bin/$REV
SF=$B/sf
OUT=/work/results/calibration
[ "${ONLY_G4:-0}" = 1 ] || { rm -rf "$OUT"; mkdir -p "$OUT"; }
FFS=""
R=/mem/cal; BASE=$R/base; MNT=$R/mnt; SOCK=$R/ffs.sock
mount_ffs() { # faultfs flags...
	umount -l "$MNT" 2>/dev/null
	mkdir -p "$BASE" "$MNT"
	taskset -c 4-5 "$SF" faultfs -base "$BASE" -mount "$MNT" -ctl "$SOCK" -log "$R/sync.log" "$@" > "$R/ffs.out" 2>&1 &
	FFS=$!
	for i in $(seq 1 100); do "$SF" ctl "$SOCK" stats >/dev/null 2>&1 && return 0; sleep 0.1; done
	echo "faultfs did not mount: $(cat "$R/ffs.out")"; return 1
}
unmount_ffs() { "$SF" ctl "$SOCK" quit >/dev/null 2>&1; [ -n "$FFS" ] && wait $FFS 2>/dev/null; umount -l "$MNT" 2>/dev/null; true; }
reset() { unmount_ffs; rm -rf "$R"; mkdir -p "$R"; }
echo "rev $REV" > "$OUT/REV"

if [ "${ONLY_G4:-0}" = 1 ]; then FLOOR=$(cat "$OUT/floor_ms"); cp "$OUT/g4.txt" "$OUT/g4-without-bytefloor.txt"; fi
if [ "${ONLY_G4:-0}" != 1 ]; then
# ---- the FUSE floor: delays off, 20,000 synced 4 KiB appends
reset; mount_ffs -dist none
taskset -c 0-3 "$B/syncbench" "$MNT" 20000 append | tee "$OUT/floor.txt"
FLOOR=$(sed -n 's/.*p50=\([0-9.]*\)ms.*/\1/p' "$OUT/floor.txt")
echo "$FLOOR" > "$OUT/floor_ms"
unmount_ffs
# tmpfs alone, for comparison
mkdir -p /mem/cal-raw; taskset -c 0-3 "$B/syncbench" /mem/cal-raw 20000 append | tee "$OUT/tmpfs.txt"; rm -rf /mem/cal-raw

# ---- G1: first-build's stage 1a demonstration on the mount, delays off
reset; mount_ffs -dist none
( cd "$B" && TMPDIR=$MNT KVMEMBER=$B/kvmember timeout 900 bash ./stage1a.sh ) > "$OUT/g1.txt" 2>&1
echo "g1 rc=$?" | tee -a "$OUT/g1.txt"
unmount_ffs

# ---- G2: SQLite WAL on the mount, two processes
reset; mount_ffs -dist none
{
	"$SF" sqlprobe hold "$MNT/probe.db" 3 &
	HOLD=$!
	sleep 1
	"$SF" sqlprobe write "$MNT/probe.db"
	wait $HOLD
	"$SF" sqlprobe check "$MNT/probe.db"
} > "$OUT/g2.txt" 2>&1
cat "$OUT/g2.txt"
unmount_ffs

fi
if [ "${ONLY_G4:-0}" != 1 ]; then
# ---- G3: the distribution, per phase, 20,000 syncs each
: > "$OUT/g3.txt"
for ph in base trim dumps qd32 starved; do
	reset; mount_ffs -dist /work/dist/baseline.tsv -floor "$FLOOR" -phase "$ph" -seed 7
	echo "$ph target $("$SF" distq /work/dist/baseline.tsv "$ph")" >> "$OUT/g3.txt"
	echo "$ph achieved $(taskset -c 0-3 "$B/syncbench" "$MNT" 20000 append)" >> "$OUT/g3.txt"
	unmount_ffs
done
cat "$OUT/g3.txt"

fi
# ---- G4: 1 MiB write then a sync, at B = 25 and 200, with no delay and with a constant 5 ms.
# First FUSE's own cost of carrying 1 MiB (B unlimited, no delay), credited against the queue.
reset; mount_ffs -dist none -bw 1000000
taskset -c 0-3 "$SF" iobench -dir "$MNT" -mode big -n 50 | tee "$OUT/g4-transfer.txt"
unmount_ffs
BYTEFLOOR=$(awk -v f="$FLOOR" '{for(i=1;i<=NF;i++) if($i ~ /^p50=/){sub("p50=","",$i); printf "%.3f", $i - f}}' "$OUT/g4-transfer.txt")
echo "$BYTEFLOOR" > "$OUT/bytefloor_ms"
: > "$OUT/g4.txt"
for bw in 25 200; do
	for d in none const:5; do
		reset; mount_ffs -dist "$d" -bw "$bw" -floor "$FLOOR" -bytefloor "$BYTEFLOOR"
		echo "bw=$bw dist=$d bytefloor=$BYTEFLOOR expect=$(awk -v b=$bw -v d=${d#const:} 'BEGIN{if(d=="none")d=0; printf "%.2f", 1000/b + d}')ms $(taskset -c 0-3 "$SF" iobench -dir "$MNT" -mode big -n 50)" >> "$OUT/g4.txt"
		unmount_ffs
	done
done
cat "$OUT/g4.txt"
[ "${ONLY_G4:-0}" = 1 ] && exit 0

# ---- G5: a 20 s stall, then a cut and a remount
reset; mount_ffs -dist none
( sleep 2; "$SF" ctl "$SOCK" stall 20 ) &
ST=$!
taskset -c 0-3 "$SF" iobench -dir "$MNT" -mode stallsync -n 250 > "$OUT/g5.txt" 2>&1
wait $ST
unmount_ffs
reset; mount_ffs -dist none
"$SF" iobench -dir "$MNT" -mode cutwrite > "$R/cw.out" 2>&1 &
CW=$!
sleep 2
"$SF" ctl "$SOCK" cut honest pid=$CW >> "$OUT/g5.txt" 2>&1
wait $FFS 2>/dev/null; wait $CW 2>/dev/null
mount_ffs -dist none
"$SF" iobench -dir "$MNT" -mode cutverify >> "$OUT/g5.txt" 2>&1
echo "cutverify rc=$?" >> "$OUT/g5.txt"
# the same with a torn cut: the synced part must still be there
unmount_ffs
reset; mount_ffs -dist none -meta strict
"$SF" iobench -dir "$MNT" -mode cutwrite > "$R/cw.out" 2>&1 &
CW=$!
sleep 2
"$SF" ctl "$SOCK" cut torn seed=3 pid=$CW >> "$OUT/g5.txt" 2>&1
wait $FFS 2>/dev/null; wait $CW 2>/dev/null
mount_ffs -dist none
echo "torn, strict: $(cmp -l "$MNT/iobench.dat" "$R/iobench.expected" 2>&1 | head -c 300)" >> "$OUT/g5.txt"
ls -la "$MNT" >> "$OUT/g5.txt"
unmount_ffs
cat "$OUT/g5.txt"
echo calibration done
