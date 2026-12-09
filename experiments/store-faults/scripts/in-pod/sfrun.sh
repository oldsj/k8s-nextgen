#!/usr/bin/env bash
# In the pod: run one scenario run by its ID, for example 1b-1k or 3b-04.
#   sfrun.sh RUN_ID
# Environment: REV (first-build commit, a directory under /work/bin),
# SLOT (0 to 3: separate mount, socket and port, so runs can share a pod),
# PIN=1 to pin the member to CPUs 0-3, faultfs to 4-5 and the generator to 6-7,
# FLOOR (ms, the measured FUSE floor), BW (MiB/s, default 100).
set -uo pipefail
ID=$1
REV=${REV:?}
SLOT=${SLOT:-0}
FLOOR=${FLOOR:-0.25}
BYTEFLOOR=${BYTEFLOOR:-0}
BW=${BW:-100}
SF=/work/bin/$REV/sf
D=/work/dist
SCEN=${ID%%-*}; SCEN=s${SCEN:0:1}
# Results from commits after 9aa4194 sit beside the older ones: ID@REV[-DBCHECK].
SUFFIX=""
case $REV in 9aa4194|d03e141) ;; *) SUFFIX="@$REV" ;; esac
[ -n "${DBCHECK:-}" ] && SUFFIX="${SUFFIX:-@$REV}-$DBCHECK"
OUT=/work/results/$SCEN/$ID$SUFFIX
rm -rf "$OUT"; mkdir -p "$OUT"
echo "$REV" > "$OUT/REV"
ROOT=/mem/s$SLOT
mkdir -p "$ROOT"
PORT=$((7070 + SLOT))
SIZE=homelab
DIST=$D/baseline.tsv
QUEUE=fifo
META=eager
SEED=$(printf '%s' "$ID" | cksum | cut -d' ' -f1)
ARGS=(-rate 12 -dur 600 -grace 90 -outage 60 -on-exit restart)
FFX=""
case $ID in *-1k|*-1k-*) SIZE=1k ;; esac

# random cut times for 3b to 3d: K cuts, each after a 5 s burst at 300 a second
cuts() { # K MODE
	local k=$1 mode=$2 t=30
	RANDOM=$((SEED % 32768))
	for i in $(seq 1 "$k"); do
		t=$((t + RANDOM % 20))
		ARGS+=(-window "$((t - 5)):$t:300:burst$i:update" -at "$t:cut $mode $((SEED + i))")
		t=$((t + 60 + 40))
	done
	ARGS+=(-dur $((t + 10)))
}

case $ID in
# ---- scenario 1: a 20 s stall at 120 s, 600 s runs
1a-*) ARGS+=(-at "120:ctl stall 20") ;;
1b-*) ARGS+=(-at "120:ctl stall 20 on=state.db") ;;
1c-*) ARGS+=(-at "119.5:ctl stall 20 on=copy.data.tmp" -at "120:snapshot") ;;
1d-*) ARGS+=(-at "120:ctl stall 20 ops=all") ;;
1e-*) ARGS+=(-at "120:restart_stall 20") ;;
1f-*) ARGS+=(-at "100:ctl slow 500" -at "200:ctl slow 500" -at "250:ctl slow 1000" -at "300:ctl slow 500" -at "400:ctl slow 500" -at "500:ctl slow 1000"
	-excl "100:105,200:205,250:255,300:305,400:405,500:505") ;;
# ---- scenario 2: 15 minutes of steal in a 20-minute run
# 2a5: the short form, 5 minutes of steal in a 7-minute run
2a5-*) ARGS+=(-dur 420 -at "60:steal 0.62 300" -at "120:snapshot" -at "240:snapshot" -at "330:snapshot") ;;
2a-*) ARGS+=(-dur 1200 -at "120:steal 0.62 900" -at "300:snapshot" -at "600:snapshot" -at "900:snapshot") ;;
2b-*) ARGS+=(-dur 1200 -at "120:steal 0.62 900" -at "300:snapshot" -at "600:snapshot" -at "900:snapshot"
	-at "120:ctl phase starved" -at "1020:ctl phase base") ;;
2c-*) ARGS+=(-dur 1200 -at "120:renice 2" -at "120:hog 0-3 4 900 0" -at "120:hog 0-3 2 900 2"
	-at "300:snapshot" -at "600:snapshot" -at "900:snapshot") ;;
# ---- scenario 3: power cuts
3a-*) # 3a-POINT-META: a crash point, then faultfs rolls back
	P=${ID#3a-}; META=${P##*-}; P=${P%-*}
	case $P in
	log-synced|apply-before|apply-after) N=200 ;;
	apply-mid) N=150 ;;
	checkpoint-mid) N=5 ;;
	*) N=1 ;;
	esac
	ARGS+=(-crash "$P@$N" -snapshot-every 1000 -window "20:25:300:burst:update" -on-exit cut -dur 150) ;;
3b-*) cuts 3 honest; ARGS+=(-on-exit stop) ;;
3c-*) cuts 3 torn; ARGS+=(-on-exit stop) ;;
3d-*) cuts 2 honest; ARGS+=(-on-exit stop) ;;
3e-*) ARGS+=(-dur 1980 -outage 1800 -at "60:cut honest 1" -on-exit stop) ;;
3f-*) ARGS+=(-dur 480 -at "60:cut honest 1" -after-cut "phase qd32" -at "425:ctl phase base" -on-exit stop) ;;
# ---- scenario 4: a runaway writer
# 4a5: the short form, a 5-minute runaway (60 to 360 s) in a 7-minute run
4a5-*) ARGS+=(-dur 420 -window "60:110:24:runaway:create" -window "110:310:62:runaway:create" -window "310:360:24:runaway:create") ;;
4a-*) ARGS+=(-dur 1200 -window "180:330:24:runaway:create" -window "330:630:62:runaway:create" -window "630:780:24:runaway:create") ;;
4b-*) ARGS+=(-dur 900 -ramp "1.5:60:200:0.95") ;;
# ---- scenario 5: a flush acknowledged but lost; 5a-W-k and 5b-W-k
5a-*|5b-*) W=$(echo "$ID" | cut -d- -f2)
	MODE=honest; [ "${ID:1:1}" = b ] && MODE=unordered
	ARGS+=(-dur $((30 + W + 60)) -outage 10 -at "30:ctl freeze" -at "$((30 + W)):cut $MODE $SEED" -lostflush -on-exit stop) ;;
# ---- scenario 6: the steady state and neighbours
6a-*|6d-*|6e-*) ARGS+=(-at "200:ctl slow 500" -at "400:ctl slow 1000" -excl "200:205,400:405")
	case $ID in 6d-*) QUEUE=syncfirst ;; esac ;;
6b-*) # 6b-BW-TABLE[-1k]
	BW=$(echo "$ID" | cut -d- -f2); T=$(echo "$ID" | cut -d- -f3)
	DIST=$D/$T.tsv
	ARGS+=(-dur 300 -at "100:ctl slow 500" -at "200:ctl slow 1000" -excl "100:105,200:205") ;;
6c-phases) ARGS+=(-dur 900 -at "120:ctl phase trim" -at "420:ctl phase base" -at "540:ctl phase dumps" -at "600:ctl phase base"
	-at "720:ctl phase qd32" -at "840:ctl phase base") ;;
6c-qd32) ARGS+=(-dur 300 -at "60:ctl phase qd32" -at "60:ctl neighbour $((BW / 2))" -at "240:ctl phase base" -at "240:ctl neighbour 0") ;;
t-*) ARGS+=(-dur 60) ;; # a smoke test
*) echo "unknown run $ID" >&2; exit 2 ;;
esac

TPL=/work/tpl/$REV/$SIZE
[ -d "$TPL" ] || { echo "no template $TPL; run seed.sh" >&2; exit 2; }
PINS=()
if [ "${PIN:-0}" = 1 ]; then
	PINS=(taskset -c 6-7)
	ARGS+=(-member-cpus 0-3 -ffs-cpus 4-5)
fi
[ -n "${DBCHECK:-}" ] && ARGS+=(-db-check "$DBCHECK")
FFS="-dist $DIST -bw $BW -queue $QUEUE -meta $META -floor $FLOOR -bytefloor $BYTEFLOOR -seed $SEED"
echo "run $ID rev $REV slot $SLOT size $SIZE ffs: $FFS" > "$OUT/cmd.txt"
printf '%q ' "${ARGS[@]}" >> "$OUT/cmd.txt"; echo >> "$OUT/cmd.txt"
"${PINS[@]}" "$SF" scenario -run "$OUT" -tpl "$TPL" -base "$ROOT/base" -mnt "$ROOT/mnt" -addr "127.0.0.1:$PORT" \
	-size "$SIZE" -gseed "$SEED" -ffs "$FFS" "${ARGS[@]}" > "$OUT/scenario.out" 2>&1
rc=$?
case $ID in 4a*) "$SF" dbstat "$TPL/state.db" > "$OUT/dbstat-before.json"; "$SF" dbstat "$ROOT/base/state.db" > "$OUT/dbstat-after.json" ;; esac
du -sk "$ROOT/base" > "$OUT/dirsize.txt"
echo "rc=$rc" >> "$OUT/cmd.txt"
exit $rc
