#!/usr/bin/env bash
# Long-pause attacks (REPORT-stage2.md, "The long pause"), at time scale 10: keepalive 0.5 s,
# silence 1.5 s, expiry 3 s, Grace 6.5 s, progress deadline 8 s, backoff 0.5 s doubling.
#
# Each case starts a fresh server and fake-a holding: h1 to h3 (ok, converged), lt (late:3s,
# placed but not yet ready: mid-start), cb (crashready:400ms: a crash loop, often mid-backoff),
# rt (ok, deleted just before the pause: mid-retirement), and a second agent F2 under fake-a,
# retrying. The claim: on return no instance is replaced or restarted, no outcome fails, and no
# decision is written beyond what fresh reports call for (lt converging, cb's own loop, rt's
# retirement); F2 never takes over while fake-a's agent lives.
#
#   CASES="stop:1.4 stop:3.1 kill:6.6 rep dead agent:4" NEXTGEN=... verify/stage2/pause.sh
#   stop:S   SIGSTOP the server for S seconds
#   kill:S   kill -9 the server, restart it S seconds later
#   rep      SIGSTOP for 1.2 s every 1.6 s, 25 times
#   dead:S   kill -9 fake-a's agent, then SIGSTOP the server S seconds: how long until F2 takes over
#   agent:S  SIGSTOP fake-a's agent (not the server) for S seconds
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
CASES=${CASES:-"stop:1.4 stop:1.6 stop:2.9 stop:3.1 stop:6.4 stop:6.6 stop:7.9 stop:8.1 stop:12 stop:30 kill:3.1 kill:6.6 kill:12 rep dead:12 agent:2 agent:4 agent:10"}
GRACE_MS=6500

prepare() {
	setup
	tenant pz
	fake fake-a "$WORK/fa" "h1=ok,h2=ok,h3=ok,lt=late:3s,cb=crashready:400ms,rt=ok"
	A=$FPID
	applyw pz "$(wl h1)" "$(wl h2)" "$(wl h3)" "$(wl cb)" "$(wl rt)"
	for h in h1 h2 h3 rt; do waitfor 15 '^converged$' view workload $h --tenant pz --field outcome.state || die "$h did not converge"; done
	INC=$(cat "$WORK/fa/incarnation")
	fake fake-a "$WORK/f2" "h1=ok"
	F2=$FPID
	applyw pz "$(wl lt)"
	waitfor 10 '^1$' view workload lt --tenant pz --field instance.generation || die "lt not placed"
	[ "$(vf pz lt ready)" != ready ] || say "  (lt was already ready)"
	HS=""
	for h in h1 h2 h3; do HS="$HS $(vf pz $h instance.generation)/$(vf pz $h outcome.changeset)"; done
	nx get workload rt --tenant pz --field id
	RTID=$OUT
	nx delete workload rt --tenant pz
	FROM=$(field last)
	CBGEN=$(vf pz cb instance.generation)
}

judge() {
	local label=$1 now n h
	now=""
	for h in h1 h2 h3; do now="$now $(vf pz $h instance.generation)/$(vf pz $h outcome.changeset)"; done
	[ "$now" = "$HS" ] || broke "$label: h1 to h3 changed: [$HS] -> [$now]"
	for h in h1 h2 h3; do [ "$(vf pz $h outcome.state)" = converged ] || broke "$label: $h is $(vf pz $h outcome.state)"; done
	lo=$(vf pz lt outcome.state)
	[ "$lo" = converged ] || broke "$label: lt's outcome is $lo, want converged"
	[ "$(vf pz lt instance.generation)" = 1 ] || broke "$label: lt restarted, now generation $(vf pz lt instance.generation)"
	[ "$(nodef fake-a incarnation)" = "$INC" ] || broke "$label: fake-a was taken over"
	grep -q '^welcomed' "$WORK/f2/log" && broke "$label: F2 opened a session"
	n=$(dec_count "$FROM")
	nx decisions --from "$FROM"
	other=$(say "$OUT" | grep -v ' cb\| cb/0\|rt\b\|rt/0' | grep -v 'lt.*converged\|outcome lt' )
	say "  $label: $n decisions since the mark; lt $lo; cb generation $CBGEN -> $(vf pz cb instance.generation); rt $(nx get --id "$RTID" --field state; say "$OUT")"
	if [ -n "$other" ]; then
		say "$other" | sed 's/^/    other: /'
		say "$other" | grep -q 'lt' && say "$other" | grep -vq converged && broke "$label: a decision about lt other than converging"
		say "$other" | grep -Eq 'h1|h2|h3|node_session' && broke "$label: a decision about h1 to h3 or a node_session"
	fi
	nf=$(field failed_entries)
	[ "$nf" = 0 ] || broke "$label: failed_entries $nf"
}

finish() {
	stopserver
	for p in $FAKES; do kill -9 $p 2>/dev/null; done
	wait 2>/dev/null
	FAKES="" LISTEN="" URL=""
	rm -rf "$D" "$TOK" "$D.out" "$D.err" "$WORK"/f*
}

for c in $CASES; do
	kind=${c%%:*}
	s=${c#*:}
	say "== $c"
	prepare
	case $kind in
	stop)
		p0=$(field pauses)
		kill -STOP "$PID"
		sleep "$s"
		kill -CONT "$PID"
		sleep_ms $((GRACE_MS + 3000))
		say "  pauses $p0 -> $(field pauses), last_pause_ms $(field last_pause_ms)"
		judge "$c"
		;;
	kill)
		kill9
		sleep "$s"
		serve
		sleep_ms $((GRACE_MS + 3000))
		judge "$c"
		;;
	rep)
		for i in $(seq 1 25); do kill -STOP "$PID"; sleep 1.2; kill -CONT "$PID"; sleep 0.4; done
		sleep_ms $((GRACE_MS + 3000))
		say "  pauses $(field pauses)"
		judge "$c"
		;;
	dead)
		kill -9 "$A"
		wait "$A" 2>/dev/null
		t0=$(now_ms)
		kill -STOP "$PID"
		sleep "$s"
		kill -CONT "$PID"
		t1=$(now_ms)
		inc2=$(cat "$WORK/f2/incarnation")
		if waitfor 30 "^$inc2\$" node fake-a --field incarnation; then
			t2=$(now_ms)
			say "  fake-a's agent died; F2 took over $(secs $((t2 - t1))) s after the resume ($(secs $((t2 - t0))) s after the death); Grace is 6.5 s"
			[ $((t2 - t1)) -ge $GRACE_MS ] || broke "$c: F2 took over $(secs $((t2 - t1))) s after the resume, before Grace"
		else
			broke "$c: F2 never took over a dead node within 30 s of the resume"
		fi
		nx decisions --from "$FROM"
		say "$OUT" | sed 's/^/    /'
		;;
	agent)
		# without F2, so expiry lets nobody take over
		kill -9 "$F2" 2>/dev/null
		kill -STOP "$A"
		t0=$(now_ms)
		sleep "$s"
		kill -CONT "$A"
		sleep_ms $((GRACE_MS + 3000))
		say "  fake-a's agent stopped $s s (expiry 3 s, progress deadline 8 s): lt $(vf pz lt outcome.state), node session $(nodef fake-a session)"
		nx decisions --from "$FROM"
		say "$OUT" | grep -v ' cb' | sed 's/^/    /'
		;;
	esac
	finish
done
result
