#!/usr/bin/env bash
# Write-rate attacks (REPORT-stage2.md, "Write-rate bounds"). At time scale 10, one scaled ten
# minutes is 60 s. Each workload's decisions are counted in its first ten scaled minutes and in
# the next ten, against the plan's table: a flap 14 then 6, a crash loop 27 then 10, and the
# damping bound of 6 + T/100 s diagnosis transitions (12 per ten minutes).
#
#   NEXTGEN=bin/nextgen verify/stage2/rate.sh           # every case
#   CASES="alt" NEXTGEN=... verify/stage2/rate.sh       # one case: alt rev many agent
#
# alt:   a caller that is never ready (listens on 9090, declares 8080) calls a callee that flaps
#        but declares ready_within 10 min, so the callee never opens a diagnosis of its own. The
#        caller's candidate swings between R0107 (callee fresh not ready) and R0105 (callee
#        ready). A change of code is a replacement, which the bucket never refuses.
# rev:   a flapping workload whose writer alternates a live field every 5 s (50 scaled s).
# many:  20 flapping and 20 crash-looping workloads at once in one tenant.
# agent: an agent restarted (kill -9) on its own directory every 0.5 s for 60 s; then a new agent
#        incarnation (a new directory) every time, each waiting out the expiry.
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
CASES=${CASES:-"alt rev many agent"}
TEN=60000
wants() { case " $CASES " in *" $1 "*) return 0 ;; esac; return 1; }

# windows TENANT WORKLOAD FROM MID: decisions in the first and second window, by kind.
windows() {
	local t=$1 w=$2 from=$3 mid=$4 a b
	a=$(($(dec_count "$from" --tenant "$t" --workload "$w") - $(dec_count "$mid" --tenant "$t" --workload "$w")))
	b=$(dec_count "$mid" --tenant "$t" --workload "$w")
	W1=$a W2=$b
	say "  $w: first ten scaled minutes $a, next $b; by kind since start:$(bykind "$from" "$t" "$w")"
}

if wants alt; then
	say "== alt: a caller swinging between R0105 and R0107"
	setup
	tenant ra
	fake fake-a "$WORK/fa" "api=flap:400ms/400ms,web=listen:9090,api2=flap:1300ms/700ms,web2=listen:9090,api3=flap:4s/4s,web3=listen:9090"
	from=$(field last)
	applyw ra "$(wl api '"ready_within": "600s"')" "$(wl web '"calls": ["api"]')" \
		"$(wl api2 '"ready_within": "600s"')" "$(wl web2 '"calls": ["api2"]')" \
		"$(wl api3 '"ready_within": "600s"')" "$(wl web3 '"calls": ["api3"]')"
	[ "$CODE" = 0 ] || die "apply: $OUT"
	sleep_ms $TEN
	mid=$(field last)
	sleep_ms $TEN
	for w in web web2 web3; do
		windows ra $w "$from" "$mid"
		tr=$(dec_count "$from" --tenant ra --workload $w --kind diagnosis)
		[ "$W1" -le 14 ] || broke "$w wrote $W1 decisions in its first ten scaled minutes, over the flap's 14"
		[ "$W2" -le 6 ] || broke "$w wrote $W2 decisions in its second ten scaled minutes, over the flap's 6"
		[ "$tr" -le 18 ] || broke "$w made $tr diagnosis decisions in twenty scaled minutes, over 6 + 1200/100 = 18 transitions"
	done
	for w in api api2 api3; do windows ra $w "$from" "$mid"; done
	nx decisions --from "$from" --tenant ra --workload web --kind diagnosis
	say "  web's diagnosis decisions, first 6:"
	say "$OUT" | head -6 | sed 's/^/    /'
	say "  failed_entries $(field failed_entries)"
	stopserver
	for p in $FAKES; do kill -9 $p 2>/dev/null; done
	FAKES="" LISTEN="" URL=""
	rm -rf "$D" "$TOK" "$D.out" "$D.err"
fi

if wants rev; then
	say "== rev: a flapping workload whose writer changes a live field every 50 scaled s"
	setup
	tenant rb
	fake fake-a "$WORK/fb" "rv=flap:400ms/400ms,re=crashready:400ms"
	from=$(field last)
	applyw rb "$(wl rv)" "$(wl re)"
	t0=$(now_ms)
	i=0
	mid=""
	while [ $(($(now_ms) - t0)) -lt $((2 * TEN)) ]; do
		sleep_ms 5000
		i=$((i + 1))
		rw=$((1 + i % 2))
		applyw rb "$(wl rv "\"ready_within\": \"${rw}s\"")" "$(wl re "\"env\": {\"V\": \"$i\"}")"
		[ "$CODE" = 0 ] || say "  apply $i: $OUT"
		[ -z "$mid" ] && [ $(($(now_ms) - t0)) -ge $TEN ] && mid=$(field last)
	done
	say "  the writer applied $i changesets (each changes rv's ready_within and re's env)"
	windows rb rv "$from" "$mid"
	windows rb re "$from" "$mid"
	say "  (the plan: a new revision refills the bucket; the writer's changesets are bounded by the fair queue, not by the damping bound)"
	stopserver
	for p in $FAKES; do kill -9 $p 2>/dev/null; done
	FAKES="" LISTEN="" URL=""
	rm -rf "$D" "$TOK" "$D.out" "$D.err"
fi

if wants many; then
	say "== many: 20 flaps and 20 crash loops at once, one tenant"
	setup
	tenant rm
	s=""
	cs=()
	for i in $(seq -w 1 20); do
		s="$s,f$i=flap:400ms/400ms,c$i=crashready:400ms"
		cs+=("$(wl f$i)" "$(wl c$i)")
	done
	fake fake-a "$WORK/fm" "${s#,}"
	from=$(field last)
	applyw rm "${cs[@]}"
	[ "$CODE" = 0 ] || die "apply: $OUT"
	sleep_ms $TEN
	mid=$(field last)
	sleep_ms $TEN
	mf1=0 mf2=0 mc1=0 mc2=0 tot1=0 tot2=0
	for i in $(seq -w 1 20); do
		a=$(($(dec_count "$from" --tenant rm --workload f$i) - $(dec_count "$mid" --tenant rm --workload f$i)))
		b=$(dec_count "$mid" --tenant rm --workload f$i)
		c=$(($(dec_count "$from" --tenant rm --workload c$i) - $(dec_count "$mid" --tenant rm --workload c$i)))
		d=$(dec_count "$mid" --tenant rm --workload c$i)
		[ $a -gt $mf1 ] && mf1=$a
		[ $b -gt $mf2 ] && mf2=$b
		[ $c -gt $mc1 ] && mc1=$c
		[ $d -gt $mc2 ] && mc2=$d
		tot1=$((tot1 + a + c)) tot2=$((tot2 + b + d))
		[ $a -le 14 ] && [ $b -le 6 ] || broke "f$i wrote $a then $b (table 14, 6)"
		[ $c -le 27 ] && [ $d -le 10 ] || broke "c$i wrote $c then $d (table 27, 10)"
	done
	say "  worst flap: $mf1 then $mf2 (table 14, 6); worst crash loop: $mc1 then $mc2 (table 27, 10)"
	say "  all 40 together: $tot1 then $tot2 decisions; status: decision_refusals $(field decision_refusals), decision_resends $(field decision_resends), decision_longest_wait_ms $(field decision_longest_wait_ms)"
	say "  failed_entries $(field failed_entries)"
	stopserver
	for p in $FAKES; do kill -9 $p 2>/dev/null; done
	FAKES="" LISTEN="" URL=""
	rm -rf "$D" "$TOK" "$D.out" "$D.err"
fi

if wants agent; then
	say "== agent: an agent that reconnects in a loop"
	setup
	tenant rc
	fake fake-c "$WORK/c" "rcw=ok"
	applyw rc "$(wl rcw)"
	waitfor 15 '^converged$' view workload rcw --tenant rc --field outcome.state || die "rcw did not converge"
	from=$(field last)
	n=0
	t0=$(now_ms)
	while [ $(($(now_ms) - t0)) -lt 60000 ]; do
		kill -9 $FPID 2>/dev/null
		wait $FPID 2>/dev/null
		fake fake-c "$WORK/c" "rcw=ok"
		n=$((n + 1))
		sleep_ms 500
	done
	sleep_ms 2000
	say "  (a) the same incarnation restarted $n times in 60 s: $(dec_count "$from") decisions in all, $(dec_count "$from" --kind node_session) node_session; rcw at generation $(vf rc rcw instance.generation), outcome $(vf rc rcw outcome.state)"
	[ "$(dec_count "$from")" = 0 ] || { nx decisions --from "$from"; broke "decisions written while the same incarnation reconnected: $OUT"; }
	from=$(field last)
	n=0
	t0=$(now_ms)
	while [ $(($(now_ms) - t0)) -lt 60000 ]; do
		kill -9 $FPID 2>/dev/null
		wait $FPID 2>/dev/null
		n=$((n + 1))
		fake fake-c "$WORK/c$n" "rcw=ok"
		# wait until this incarnation holds the node, then replace it at once
		inc=""
		for j in $(seq 1 100); do inc=$(cat "$WORK/c$n/incarnation" 2>/dev/null) && [ -n "$inc" ] && break; sleep 0.05; done
		waitfor 10 "^$inc\$" node fake-c --field incarnation || say "  incarnation $n did not take over in 10 s"
	done
	sleep_ms 2000
	ns=$(dec_count "$from" --kind node_session)
	w=$(dec_count "$from" --tenant rc --workload rcw)
	say "  (b) $n new incarnations in 60 s (ten scaled minutes): $ns node_session decisions, $w decisions for rcw:$(bykind "$from" rc rcw); rcw at generation $(vf rc rcw instance.generation)"
	say "  (the plan: at most one takeover per node per expiry; expiry is 3 s here, so up to 20 per 60 s)"
	[ "$ns" -le 20 ] || broke "$ns takeovers in 60 s, over one per expiry"
	stopserver
	for p in $FAKES; do kill -9 $p 2>/dev/null; done
	FAKES="" LISTEN="" URL=""
fi
result
