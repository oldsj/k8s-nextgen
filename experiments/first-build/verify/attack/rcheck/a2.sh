#!/usr/bin/env bash
# a2.sh [BASE STEP [MODE]]: attack (a) and (b), the race. N replace-now workloads on node a, in
# G groups. a is stopped; group k's changeset lands BASE + k*STEP seconds later, around the
# expiry (3 s at this scale), and sets its workloads to stay (MODE stay), or to stay with a mount
# of a pinned volume already fixed on node a (MODE mount), or holds them (MODE hold).
# A break: a replacement of W committed at an index after the changeset that changed W.
# It reads, for each replaced W, the workload as it was one index before the replacement.
. "$(dirname "$0")/lib.sh"
BASE=${1:-2.95} STEP=${2:-0.03} MODE=${3:-stay}
N=24 G=8 PER=3
init "a2-$MODE"
start1
if [ "$MODE" = mount ]; then
	# Volumes v0..vN-1, each fixed on node a by a workload p that mounts it and then drops the
	# mount: a pinned volume with data on a, attached by nobody.
	{
		printf '{"changes":['
		i=0
		while [ $i -lt $N ]; do
			[ $i -gt 0 ] && printf ','
			printf '{"op":"put","kind":"volume","name":"v%d","fields":{"class":"pinned","size":"64Mi"}},' $i
			printf '{"op":"put","kind":"workload","name":"p%d","fields":{"image":"%s","memory":"32Mi","mounts":[{"volume":"v%d","path":"/data"}]}}' $i "$IMG" $i
			i=$((i + 1))
		done
		printf ']}'
	} >"$WORK/vols.json"
	ap "$WORK/vols.json"
	[ "$CODE" = 0 ] || die "apply vols: $OUT"
	i=0
	while [ $i -lt $N ]; do waitv 60 p$i instance.state placed || die "p$i not placed"; i=$((i + 1)); done
	{
		printf '{"changes":['
		i=0
		while [ $i -lt $N ]; do
			[ $i -gt 0 ] && printf ','
			printf '{"op":"put","kind":"workload","name":"p%d","fields":{"image":"%s","memory":"32Mi"}}' $i "$IMG"
			i=$((i + 1))
		done
		printf ']}'
	} >"$WORK/drop.json"
	ap "$WORK/drop.json"
	[ "$CODE" = 0 ] || die "apply drop: $OUT"
	sleep 2
	nx list volume_node --tenant sp
	note "volume_node rows naming node a: $(say "$OUT" | grep -c 'node = "a"')"
	say "$OUT" | head -8 | cut -c1-160
fi
{
	printf '{"changes":['
	i=0
	while [ $i -lt $N ]; do
		[ $i -gt 0 ] && printf ','
		printf '{"op":"put","kind":"workload","name":"r%d","fields":{"image":"%s","memory":"32Mi","cut_off":"replace-now"}}' $i "$IMG"
		i=$((i + 1))
	done
	printf ']}'
} >"$WORK/all.json"
ap "$WORK/all.json"
[ "$CODE" = 0 ] || die "apply all: $OUT"
i=0
while [ $i -lt $N ]; do waitv 30 r$i instance.state placed || die "r$i not placed"; i=$((i + 1)); done
startb --test-frames "$WORK/b.frames"
case $MODE in
stay) CH=',"cut_off":"stay"' ;;
mount) CH=',"cut_off":"stay","mounts":[{"volume":"db","path":"/data"}]' ;;
hold) CH=',"cut_off":"replace-now","hold":"recovering"' ;;
esac
k=0
while [ $k -lt $G ]; do
	{
		printf '{"changes":['
		j=0
		while [ $j -lt $PER ]; do
			[ $j -gt 0 ] && printf ','
			x=$((k * PER + j))
			if [ "$MODE" = mount ]; then
				printf '{"op":"put","kind":"workload","name":"r%d","fields":{"image":"%s","memory":"32Mi","cut_off":"stay","mounts":[{"volume":"v%d","path":"/data"}]}}' $x "$IMG" $x
			else
				printf '{"op":"put","kind":"workload","name":"r%d","fields":{"image":"%s","memory":"32Mi"%s}}' $x "$IMG" "$CH"
			fi
			j=$((j + 1))
		done
		printf ']}'
	} >"$WORK/g$k.json"
	k=$((k + 1))
done
sleep 7 # past the grace of the start, so the expiry is the close plus Expiry
I0=$(last)
stopnode a
k=0
while [ $k -lt $G ]; do
	(
		sleep "$(echo "$BASE + $k * $STEP" | bc -l)"
		NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" apply -f "$WORK/g$k.json" --tenant sp --dir "$D" >"$WORK/g$k.out" 2>&1
		echo "exit $?" >>"$WORK/g$k.out"
	) &
	k=$((k + 1))
done
sleep 9
grep -n "connection closed" "$D.out" | tail -1 | cut -c1-80
grep "placed again as generation" "$D.out" | awk '{print $1}' | sed -n '1p;$p' | tr '\n' ' '
say "(first and last replacement on the server's log)"
k=0
while [ $k -lt $G ]; do note "group $k: $(tail -1 "$WORK/g$k.out") $(grep -c 'update workload' "$WORK/g$k.out") updates"; k=$((k + 1)); done
nx decisions --from "$I0" --controller controller:instances
DEC=$OUT
BROKEN=0 MOVED=0 STAYED=0 LASTB=""
i=0
while [ $i -lt $N ]; do
	w=r$i
	d=$(say "$DEC" | grep -F " controller:instances workload $w: $w/0: placed again as generation" | tail -1 | awk '{print $1}')
	if [ -n "$d" ]; then
		MOVED=$((MOVED + 1))
		before="${d%.*}.$((${d#*.} - 1))"
		nx get workload $w --tenant sp --at "$before" --field cut_off; c=$OUT
		nx get workload $w --tenant sp --at "$before" --field hold; h=$OUT
		nx get workload $w --tenant sp --at "$before" --field mounts; m=$OUT
		nx get workload $w --tenant sp --at "$before" --field rev; r=$OUT
		[ "$m" = "[]" ] && m=""
		if [ "$c" != replace-now ] || [ -n "$m" ] || { [ -n "$h" ] && [ "$h" != none ]; }; then
			BROKEN=$((BROKEN + 1))
			say "BROKEN: $w was placed again by the decision at $d; one index before, at $before, the workload read cut_off=\"$c\" hold=\"$h\" mounts=\"$m\""
			nx decisions --from "$I0" --tenant sp --workload $w --cause
			say "$OUT" | cut -c1-700
			nx get workload $w --tenant sp --field id; wid=$OUT
			nx history --id "$wid"
			say "$OUT" | cut -c1-260
			note "$w now: $(where $w) diag=$(vf $w diagnosis.code) cut_off=$(nx get workload $w --tenant sp --field cut_off; say "$OUT")"
			LASTB=$w
		fi
	else
		STAYED=$((STAYED + 1))
	fi
	i=$((i + 1))
done
say "a2 $MODE base $BASE step $STEP: $N workloads, $MOVED placed again, $STAYED stayed, $BROKEN placed again after their change"
[ "$BROKEN" -gt 0 ] && { sleep 3; say "== after 3 s more"; i=0; while [ $i -lt $N ]; do w=r$i; nd=$(vf $w instance.node); [ "$nd" = b ] && [ "$(nx get workload $w --tenant sp --field cut_off; say "$OUT")" != replace-now ] && note "$w: $(where $w), cut_off $(nx get workload $w --tenant sp --field cut_off; say "$OUT"), hold $(nx get workload $w --tenant sp --field hold; say "$OUT"), diag $(vf $w diagnosis.code)"; i=$((i + 1)); done; }
if [ -n "$LASTB" ]; then
	w=$LASTB
	say "== $w in full, 3 s on"
	nx view workload $w --tenant sp; say "$OUT" | cut -c1-300
	nx get instance $w/0 --tenant sp; say "$OUT" | cut -c1-300
	nx get instance $w/0 --tenant sp --field placement; pl=$OUT
	nx get --id "$pl"; say "$OUT" | cut -c1-300
	if [ "$MODE" = mount ]; then
		vn=v${w#r}
		nx get volume $vn --tenant sp; say "$OUT" | cut -c1-300
		nx list volume_node --tenant sp; say "$OUT" | grep -A8 "^$vn" | cut -c1-300
		nx get instance $w/0 --tenant sp --field id; iid=$OUT
		say "== b's state for $w ($iid)"
		grep -n -A12 "\"instance\": \"$iid\"" "$WORK/b/instances.json" | cut -c1-200 | head -30
		grep -c "$iid" "$WORK/b.frames" | sed 's/^/  frames sent to b that name it: /'
		grep "$iid" "$WORK/b.frames" | tail -1 | tr ',' '\n' | grep -n -i "mount\|volume\|generation" | head -10
	fi
	sleep 4
	say "== 4 s later"; note "$w: $(where $w) diag=$(vf $w diagnosis.code) ready=$(vf $w ready)"
	nx decisions --from "$I0" --tenant sp --workload $w; say "$OUT" | cut -c1-330
fi
exit 0
