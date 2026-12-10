#!/bin/bash
# The controller model, slice 3, after its fix round (plans/controllers.md, "After the
# independent check of slice 3", item 3): a report going stale is delivered as a change of
# instance.readiness, at a moment `waits --reports` lists. Two cases.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-confirm.sh
#   PARTS="1 2" SECS=24 N=2000 ...
#
# K1. A silent node, at time scale 1. Workloads in five states (ready and converged, ready
#     for less than the settle time, not ready inside ready_within, in backoff, flapping) are
#     explained in a loop for SECS seconds after the node stops. Each change of any
#     controller's evaluated answer must fall at a moment that `waits` or `waits --reports`
#     listed before it. A change at no listed moment is an answer that moved with time alone.
#     The audit scan must decide nothing while the node is silent and after it returns.
# K2. N workloads on one node, which stops: N reports go stale at once. How many
#     invocations, how long until the runtime is idle, how much memory, how many decisions;
#     the audit scan after it; and the same when the node returns.
# K3. The limit the fix round names: a due time of report form that is not its controller's
#     soonest is not registered, so explain computes it from the clock. A workload ready for
#     less than the settle time, with a progress deadline that comes first and a silent node,
#     is explained six times: does the time explain names for the settle wait move?
# K4. Not run unless PARTS names it; needs NEXTGEN_BASE, a binary of the commit before the
#     slice. One workload restarts in a loop until SIZES decisions are stored about it. At
#     each size explain --id is asked of this binary and, on the same store, of the base:
#     does this one answer wherever the base does?
PARTS=${PARTS:-1 2 3}
SIZES=${SIZES:-7000 7500 8000 8500}
SECS=${SECS:-24}
N=${N:-2000}
case " $PARTS " in *" 1 "*|*" 3 "*) K1SCALE=1 ;; esac
SCALE=${K1SCALE:-10}
. "$(dirname "$0")/controllers-slice3-common.sh"

# listed FILE: every moment (ms on the running clock) that waits and waits --reports list.
listed() {
	nx waits --reports
	say "$OUT" | sed -n 's/.*due at \([0-9][0-9]*\) ms .*/\1/p' >>"$1"
}
# dcount: how many decisions the store holds.
dcount() { nx decisions --from 1.0 --count; say "$OUT"; }
# clock: the running clock of the explain in $OUT.
clock() { say "$OUT" | sed -n 's/.*the running clock read \([0-9][0-9]*\) ms.*/\1/p' | head -1; }
# evald: each controller's evaluated answer, without how long is left.
evald() {
	sect | grep -E '^      controller:|evaluated now, not applied: ' |
		sed -E 's/, (in [0-9]+ ms|[0-9]+ ms ago, so its invocation is due) \(the due time/ (the due time/; s/in -?[0-9]+ ms/in N ms/g; s/[0-9]+ ms ago/N ms ago/g'
}

case " $PARTS " in *" 1 "*)
	say "== K1: a silent node; does any answer change at a moment that was not listed?"
	B=$W/k1
	SCALE=1
	up "$B" --progress-deadline 600s || exit 2
	tenant demo >/dev/null
	node "$B.f" "crash=exit:1,slow=listen:9999,flappy=flap:400ms/400ms"
	cs demo "$(wlenv web 1)"
	waitconv web demo 60 || note "web did not converge before the node stopped"
	cs demo "$(wlenv crash 1)"
	cs demo "$(wlenv flappy 1)"
	cs demo '{"op": "put", "kind": "workload", "name": "slow", "fields": {"image": "docker.io/library/busybox:1.37", "ready_within": "300s", "ports": [{"port": 8080}]}}'
	sleep 12
	cs demo "$(wlenv fresh 1)"
	sleep 2
	NAMES="web fresh slow crash flappy"
	for w in $NAMES; do eval "ID_$w=$(idof workload $w demo)"; done
	: >"$W/k1.listed"
	freeze
	listed "$W/k1.listed"
	note "the node stops. waits --reports lists: $(say "$OUT" | grep -c '^report ') reports; waits and waits --reports: $(say "$OUT" | grep -c 'due at') moments"
	D0=$(dcount); I0=$(fig controller_invocations)
	changes=0; unlisted=0; rounds=0
	end=$(($(date +%s) + SECS))
	while [ "$(date +%s)" -lt "$end" ]; do
		rounds=$((rounds + 1))
		cp "$W/k1.listed" "$W/k1.before"     # what was listed before this round's reads
		for w in $NAMES; do
			eval "id=\$ID_$w"
			ex "$id"
			[ "$CODE" = 0 ] || continue
			c=$(clock); a=$(evald)
			eval "pc=\${PC_$w:-}; pa=\${PA_$w:-}"
			if [ -n "$pa" ] && [ "$a" != "$pa" ]; then
				changes=$((changes + 1))
				# A listed moment between the last read (less 100 ms: the timer, then the invocation) and this one.
				hit=$(awk -v lo="$((pc - 100))" -v hi="$c" '$1 >= lo && $1 <= hi' "$W/k1.before" | sort -un | head -3 | tr '\n' ' ')
				d=$(diff <(say "$pa") <(say "$a") | grep '^[<>]' | sed 's/^\([<>]\) *evaluated now, not applied: /\1 /' | cut -c1-230 | tr '\n' '|')
				if [ -n "$hit" ]; then
					note "$w changed between $pc and $c ms; listed before: $hit"
				else
					unlisted=$((unlisted + 1))
					note "$w changed between $pc and $c ms, and NO moment in that time was listed before: $d"
				fi
				say "$w $pc $c [$hit] $d" >>"$W/k1.changes"
			fi
			eval "PC_$w=\$c; PA_$w=\$a"
		done
		listed "$W/k1.listed"
	done
	note "$rounds rounds of 5 explains in $SECS s; $changes changes of an evaluated answer; decisions $D0 -> $(dcount); invocations $I0 -> $(fig controller_invocations)"
	[ "$changes" -gt 0 ] || note "no answer changed: the case shows nothing"
	[ "$unlisted" = 0 ] && held "K1 each of $changes changes of an evaluated answer fell at a moment waits or waits --reports had listed" ||
		bad "K1 $unlisted of $changes changes of an evaluated answer fell at no moment that waits or waits --reports had listed (above)"
	nx waits --reports
	note "after it, waits --reports lists $(say "$OUT" | grep -c '^report ') reports"
	audit; ok "$CODE" "K1 the audit scan decides nothing with the node silent and its reports stale" "$(say "$OUT" | grep C0102 | head -2 | cut -c1-240)"
	thaw
	sleep 5
	audit; ok "$CODE" "K1 the audit scan decides nothing once the node reports again" "$(say "$OUT" | grep C0102 | head -2 | cut -c1-240)"
	stopfake; stop
	;;
esac

case " $PARTS " in *" 2 "*)
	say "== K2: $N instances whose node stops at once"
	SCALE=10
	B=$W/k2
	up "$B" --progress-deadline 600s || exit 2
	tenant demo >/dev/null
	node "$B.f" ""
	i=0
	while [ $i -lt "$N" ]; do
		{
			printf '{"changes": ['
			j=0
			while [ $j -lt 100 ] && [ $i -lt "$N" ]; do
				[ $j -gt 0 ] && printf ','
				printf '{"op": "put", "kind": "workload", "name": "b%04d", "fields": {"image": "docker.io/library/busybox:1.37"}}' "$i"
				i=$((i + 1)); j=$((j + 1))
			done
			printf ']}\n'
		} >"$W/k2.json"
		nx apply -f "$W/k2.json" --tenant demo
		[ "$CODE" = 0 ] || { note "apply of 100 workloads refused: $(say "$OUT" | head -1 | cut -c1-160)"; break; }
	done
	n=0; R=0
	while [ $n -lt 150 ]; do
		nx waits --reports; R=$(say "$OUT" | grep -c '^report ')
		[ "$R" -ge "$N" ] && break
		n=$((n + 1)); sleep 1
	done
	note "$i workloads applied; $R instances have a fresh report after $n s"
	sleep 5
	I0=$(fig controller_invocations); D0=$(dcount); L0=$(last); M0=$(rss)
	t0=$(date +%s)
	freeze
	# Idle: no report is fresh, and the count of invocations has stood still for 2 s.
	n=0; still=0; pi=$I0; slowest=0
	while [ $n -lt 120 ]; do
		g0=$(python3 -I -c 'import time; print(int(time.time()*1000))')
		nx get workload b0000 --tenant demo --field rev
		g1=$(python3 -I -c 'import time; print(int(time.time()*1000))')
		[ $((g1 - g0)) -gt "$slowest" ] && slowest=$((g1 - g0))
		ci=$(fig controller_invocations)
		nx waits --reports; R1=$(say "$OUT" | grep -c '^report ')
		if [ "$R1" = 0 ] && [ "$ci" = "$pi" ]; then still=$((still + 1)); else still=0; fi
		[ "$still" -ge 4 ] && break
		pi=$ci; n=$((n + 1)); sleep 0.5
	done
	t1=$(date +%s)
	I1=$(fig controller_invocations); D1=$(dcount); M1=$(rss)
	note "the node stops: invocations $I0 -> $I1 ($((I1 - I0)) for $R instances); idle after $((t1 - t0)) s, of which 2 s is the wait to see it; decisions $D0 -> $D1; entries $L0 -> $(last)"
	note "the server's memory $M0 -> $M1 MiB; the slowest get beside it $slowest ms; controller_failures_held $(fig controller_failures_held)"
	[ "$R1" = 0 ] && [ $((I1 - I0)) -ge "$R" ] && [ $((t1 - t0)) -le 60 ] && held "K2 $R reports went stale at once: $((I1 - I0)) invocations, idle within $((t1 - t0)) s" ||
		bad "K2 after $((t1 - t0)) s: $R1 reports still listed as fresh, $((I1 - I0)) invocations for $R instances"
	ex "$(idof workload b0000 demo)"
	note "b0000: $(rest | cut -c1-260)"
	note "b0000: diagnoses: $(now diagnoses | cut -c1-200)"
	audit; ok "$CODE" "K2 the audit scan decides nothing with $R reports stale" "$(say "$OUT" | grep C0102 | head -2 | cut -c1-240)"
	I2=$(fig controller_invocations)
	t2=$(date +%s)
	thaw
	n=0
	while [ $n -lt 120 ]; do
		nx waits --reports; R2=$(say "$OUT" | grep -c '^report ')
		[ "$R2" -ge "$R" ] && break
		n=$((n + 1)); sleep 0.5
	done
	sleep 3
	note "the node returns: $R2 fresh reports after $(($(date +%s) - t2 - 3)) s; invocations $I2 -> $(fig controller_invocations); decisions $D1 -> $(dcount); memory $(rss) MiB"
	[ "$R2" -ge "$R" ] && held "K2 every report is fresh again once the node returns" || bad "K2 $R2 of $R reports are fresh 60 s after the node returned"
	# The scan at once, while the controllers still work through what the reports invoked,
	# and again once the count of decisions has stood still for 3 s.
	audit; A1=$CODE
	note "the audit scan 3 s after the node returned: exit $A1: $(say "$OUT" | grep -c C0102) lines of C0102; $(say "$OUT" | grep -v '^ *$' | tail -2 | cut -c1-200 | tr '\n' '|')"
	n=0; still=0; pd=$(dcount)
	while [ $n -lt 150 ] && [ $still -lt 3 ]; do
		sleep 1; d=$(dcount)
		if [ "$d" = "$pd" ]; then still=$((still + 1)); else still=0; fi
		pd=$d; n=$((n + 1))
	done
	note "decisions stood still at $pd after $n s; converged outcomes: $(nx decisions --from 1.0 --controller controller:outcomes --count; say "$OUT")"
	audit; ok "$CODE" "K2 the audit scan decides nothing once the node reports again and the controllers are idle" "$(say "$OUT" | grep -v '^ *$' | tail -3 | cut -c1-240 | tr '\n' '|')"
	[ "$A1" = 0 ] || [ "$CODE" != 0 ] || note "K2 the scan that ran while the controllers were busy did not end clean (above), and the one after it did"
	stopfake; stop
	;;
esac

case " $PARTS " in *" 3 "*)
	say "== K3: a due time of report form that is not the soonest of its controller"
	SCALE=1
	B=$W/k3
	up "$B" --progress-deadline 9s || exit 2
	tenant demo >/dev/null
	node "$B.f" ""
	sleep 2
	cs demo "$(wlenv fresh 1)"
	FR=$(idof workload fresh demo)
	sleep 2.5
	freeze
	: >"$W/k3.times"
	for i in 1 2 3 4 5 6; do
		ex "$FR"
		now outcomes | sed -n 's/^waiting until \([0-9][0-9]*\) ms .*(the due time of outcome.state, report form).*/\1/p' >>"$W/k3.times"
		[ $i = 1 ] && { note "outcomes: $(now outcomes | cut -c1-110 | tr '\n' '|')"; REG=$(mem outcomes | grep 'due time' | cut -c1-160); note "memory: $REG"; }
		sleep 0.4
	done
	k=$(sort -u "$W/k3.times" | wc -l | tr -d ' '); n=$(wc -l <"$W/k3.times" | tr -d ' ')
	if [ "$n" -lt 2 ]; then
		note "K3 the settle wait was named in $n of 6 explains: the case shows nothing"
	elif [ "$k" = 1 ] && case $REG in *"report form"*) true ;; *) false ;; esac; then
		note "K3 the settle wait is the registered one here ($(head -1 "$W/k3.times") ms, the same in $n explains): the state the limit is about was not reached, and the case shows nothing"
	elif [ "$k" = 1 ]; then
		held "K3 the settle wait's due time read the same in $n explains ($(head -1 "$W/k3.times") ms)"
	else
		bad "K3 the settle wait's due time, not registered because the progress deadline comes first, read $k different times in $n explains with the node silent: $(tr '\n' ' ' <"$W/k3.times")"
	fi
	stopfake; stop
	;;
esac

case " $PARTS " in *" 4 "*)
	say "== K4: explain --id of one workload as its decisions grow, this binary and the base"
	[ -n "${NEXTGEN_BASE:-}" ] || { say "K4 needs NEXTGEN_BASE"; exit 2; }
	SCALE=20000
	B=$W/k4
	FLAGS="--progress-deadline 100000s"
	up "$B" $FLAGS || exit 2
	ADDR=$(cat "$D/nextgen.addr")
	tenant demo >/dev/null
	node "$B.f" "crash=exit:1"
	cs demo "$(wlenv crash 1)"
	CR=$(idof workload crash demo)
	count() { nx decisions --from 1.0 --target "$CR" --count; say "$OUT"; }
	worse=0; REAL=$NEXTGEN
	for size in $SIZES; do
		n=0; thaw; until [ "$(count)" -ge "$size" ] || [ $n -gt 170 ]; do n=$((n + 1)); sleep 1; done; freeze; sleep 1
		k=$(count)
		ex "$CR"; r1=$CODE; l1=$(say "$OUT" | grep -E 'error\[' | head -1 | sed 's/^ *//' | cut -c1-100)
		s1=$(say "$OUT" | grep -c 'controllers: this section could not be computed')
		kill9; NEXTGEN=$NEXTGEN_BASE
		up "$B" $FLAGS --listen "$ADDR" || exit 2
		sleep 1
		ex "$CR"; r0=$CODE; l0=$(say "$OUT" | grep -E 'error\[' | head -1 | sed 's/^ *//' | cut -c1-100)
		kill9; NEXTGEN=$REAL
		up "$B" $FLAGS --listen "$ADDR" || exit 2
		sleep 1
		[ "$r1" = 0 ] && l1=""; [ "$r0" = 0 ] && l0=""
		note "$k decisions: this binary exits $r1${l1:+ ($l1)}$([ "$s1" = 0 ] || say ', the section alone failing'); the base exits $r0${l0:+ ($l0)}"
		if [ "$r0" = 0 ] && { [ "$r1" != 0 ] || [ "$s1" != 0 ]; }; then worse=$((worse + 1)); fi
	done
	[ "$worse" = 0 ] && held "K4 at each size ($SIZES) explain answers whole wherever the base answers" ||
		bad "K4 at $worse sizes the base answers and this binary does not, or answers without its controllers section (above)"
	stopfake; stop
	;;
esac
summary
