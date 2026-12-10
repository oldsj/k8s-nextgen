#!/bin/bash
# The controller model, slice 3, attack 5: the stopped feed and its 10 s bound. The feed's
# read of the store is made to fail (the test fault runtime:fail-read:NAME:N) at the change
# to a workload named stuck, N times. The feed tries again after 0.05, 0.1, 0.2, 0.4, 0.8,
# 1.6 s and then every 2 s, so 9 failures end 9.15 s after the first and 11 end 13.15 s after.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-feed.sh
#
# F1. 9 failures (about 9 s): feed_stopped is never set; explain of another object says the
#     feed stands still while it does, and stops saying it after; audit waits and then scans.
# F2. 11 failures (about 13 s): feed_stopped is set from 10 s; audit ends at once, exit
#     non-zero, with no verdict; after the read succeeds feed_stopped is gone, explain no
#     longer says it, feed_read_failed_last says what happened, and audit scans and exits 0.
#     Does any line of a section still say the feed is stopped?
# F3. Two failing changes in a row (stuck, then stuck2), 11 failures each: is the feed called
#     stopped throughout, or does the second change start its own 10 s?
. "$(dirname "$0")/controllers-slice3-common.sh"
one() { # one TAG FAULT
	local tag=$1 B=$W/$1 t0 i fs seen=0 said=0 a0 a1
	upf "$2" "$B" || exit 2
	tenant demo >/dev/null
	cs demo "$(wlenv other 1)"
	OT=$(idof workload other demo)
	sleep 1
	cs demo "$(wlenv stuck 1)"
	t0=$(date +%s)
	ST=$(idof workload stuck demo)
	AUD=""
	for i in $(seq 1 34); do
		nx status --field feed_stopped; fs=$CODE; [ $fs = 0 ] && [ $seen = 0 ] && { seen=$(($(date +%s) - t0)); note "$tag: feed_stopped first read ${seen} s after the change: $(say "$OUT" | cut -c1-160)"; }
		ex "$OT"; case $OUT in *"the change feed"*) said=$((said + 1)) ;; esac
		if [ -z "$AUD" ] && [ $(($(date +%s) - t0)) -ge 11 ]; then
			a0=$(date +%s); audit; a1=$(date +%s)
			AUD="at $((a0 - t0)) s: exit $CODE after $((a1 - a0)) s: $(say "$OUT" | head -1 | cut -c1-200)"
		fi
		[ $(($(date +%s) - t0)) -ge 16 ] && break
		sleep 0.5
	done
	note "$tag: explain of another object named the feed in $said of its reads; audit $AUD"
	SEEN=$seen
	ex "$OT"; case $OUT in *"this run's memory: the change feed"*) AFTER=says ;; *) AFTER=silent ;; esac
	nx status --field feed_stopped; FS=$CODE
	nx status --field feed_read_failed_last; LASTF=$OUT; LASTC=$CODE
	nx status --field audit_scans_not_run; NOTRUN=$OUT
	ex "$ST"; STUCK=$(say "$OUT" | grep 'about this object' | cut -c1-200)
	a0=$(date +%s); audit; a1=$(date +%s)
	AUD2="exit $CODE after $((a1 - a0)) s: $(say "$OUT" | head -1 | cut -c1-120)"; AUD2C=$CODE
}
say "== F1: the read fails 9 times, about 9 s"
one f1 "runtime:fail-read:stuck:9"
[ "$SEEN" = 0 ] && held "F1 feed_stopped was never set for a read that failed for about 9 s" || note "F1 feed_stopped was read at $SEEN s (status calls a feed stopped from 10 s after the first failure, whether or not a later try is still to come)"
[ "$AFTER" = silent ] && [ "$FS" != 0 ] && held "F1 after the read succeeded explain no longer names the feed and feed_stopped is gone" || bad "F1 after the read succeeded: explain $AFTER, feed_stopped exit $FS"
[ "$LASTC" = 0 ] && held "F1 feed_read_failed_last: $(say "$LASTF" | cut -c1-200)" || bad "F1 feed_read_failed_last is not set after a recovery"
note "F1 the object's own section: ${STUCK:-nothing about it}"
[ "$AUD2C" = 0 ] && held "F1 audit after the recovery: $AUD2" || bad "F1 audit after the recovery: $AUD2"
stop
say "== F2: the read fails 11 times, about 13 s"
one f2 "runtime:fail-read:stuck:11"
[ "$SEEN" -ge 10 ] 2>/dev/null && held "F2 feed_stopped was set $SEEN s after the change" || bad "F2 feed_stopped first read at $SEEN s (0: never)"
case $AUD in *"exit 0"*) bad "F2 audit with the feed stopped exits 0: $AUD" ;; *"after 0 s"*|*"after 1 s"*) held "F2 audit with the feed stopped ends at once and not with 0: $AUD" ;; *) note "F2 audit with the feed stopped: $AUD" ;; esac
[ "$AFTER" = silent ] && [ "$FS" != 0 ] && held "F2 after the read succeeded feed_stopped is gone and explain no longer names the feed" || bad "F2 after the read succeeded: explain $AFTER, feed_stopped exit $FS"
note "F2 audit_scans_not_run $NOTRUN; feed_read_failed_last: $(say "$LASTF" | cut -c1-220)"
[ "$AUD2C" = 0 ] && held "F2 audit after the recovery: $AUD2" || bad "F2 audit after the recovery: $AUD2"
ex "$OT"; case $OUT in *"without a verdict"*"the change feed is stopped on"*) bad "F2 after the feed recovered and a later scan ran clean, every object's section still prints \"the change feed is stopped on ...\", inside the line of the last scan that did not run: $(say "$OUT" | grep 'without a verdict' | cut -c1-230)" ;; *) held "F2 no section says the feed is stopped once it has recovered" ;; esac
stop
say "== F3: two failing changes in a row"
B=$W/f3
upf "runtime:fail-read:stuck:11,runtime:fail-read:stuck2:11" "$B" || exit 2
tenant demo >/dev/null
cs demo "$(wlenv other 1)"; OT=$(idof workload other demo); sleep 1
cs demo "$(wlenv stuck 1)"; cs demo "$(wlenv stuck2 1)"
t0=$(date +%s); line=""; prev=""
while [ $(($(date +%s) - t0)) -lt 30 ]; do
	nx status --field feed_stopped; s=$([ $CODE = 0 ] && say "stopped on $(say "$OUT" | sed -n 's/.* to workload \([a-z0-9]*\) .*/\1/p')" || say "not stopped")
	ex "$OT"; case $OUT in *"this run's memory: the change feed"*) e="explain names the feed" ;; *) e="explain silent" ;; esac
	[ "$s; $e" != "$prev" ] && { line="$line | $(($(date +%s) - t0)) s: $s; $e"; prev="$s; $e"; }
	sleep 0.5
done
note "status and explain of another object over 30 s:$line"
nx status --field feed_read_failed_last; note "feed_read_failed_last after both: $(say "$OUT" | cut -c1-160)"
nx status --field feed_read_retries; [ "$OUT" = 22 ] && held "F3 the feed tried 22 times over two changes and then moved on" || note "F3 feed_read_retries $OUT"
case $line in *"stopped on stuck;"*"not stopped; explain names the feed"*"stopped on stuck2;"*) note "F3 between the two, for about 10 s, status has no feed_stopped while the feed has delivered nothing for 13 s and still fails: the 10 s start again at each change (explain of any object does name the failing read in that time)" ;; esac
audit; ok "$CODE" "F3 the audit scan after both recovered decides nothing and exits 0" "$(say "$OUT" | head -1 | cut -c1-160)"
stop
summary
