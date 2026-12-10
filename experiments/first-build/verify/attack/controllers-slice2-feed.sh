#!/bin/bash
# The controller model, slice 2, attack 4: the feed's resume point, and a kill -9 around it.
# Is any object left unacted, or any decision doubled?
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-feed.sh
#   SKIP01=1 ...   # skip F0 and F1;  ONLY4=1 ...   # only F4;  KS="1 2 4" ...   # the entries F2 kills at
#
# F0. The guard on the test faults: a server started with NEXTGEN_TEST_CONTROLLER_FAULT and
#     without NEXTGEN_TEST_HOOKS=1 must ignore the fault.
# F1. The resume point. scripts/controllers.sh step 2.7 changes its ten workloads in the
#     second entry after the feed stops, so their changes are still in the subscriber's
#     buffer when the store closes the feed, whatever the resume point is. Here the feed
#     stops, more than 1,024 entries of notes are written, and only then are ten workloads
#     changed, so their changes can come only from a feed resumed at the right index. Each
#     must reach generation 2 with one restart decision, and a scan after must decide nothing.
# F2. kill -9 in the middle of the work for one changeset that changes ten workloads: on
#     copies of one store, the server is killed at its Kth entry after the changeset (the
#     crash point apply-after), for several K, and started. Each workload must reach
#     generation 2 with exactly one restart decision, each outcome must converge, and a scan
#     must decide nothing.
# F3. kill -9 while the feed stands still with the ten changes not yet handed over.
# F4. A reset. The server keeps one byte of sealed log (--log-keep-bytes 1). The feed stops,
#     more than 1,024 entries are written, the ten workloads change, and a log snapshot
#     removes the entries the feed has not handed over. The feed can then not be resumed:
#     it must fall back to a scan, with the reset as the trigger, and the ten must still
#     reach generation 2 once each.
. "$(dirname "$0")/controllers-slice2-common.sh"
X=$ROOT/examples/controllers
ten() { # ten V: a changeset that puts t0..t9 with env V
	local i
	printf '{"changes": ['
	for i in 0 1 2 3 4 5 6 7 8 9; do
		[ $i = 0 ] || printf ','
		printf '{"op": "put", "kind": "workload", "name": "t%s", "fields": {"image": "docker.io/library/busybox:1.37", "env": {"V": "%s"}}}' "$i" "$1"
	done
	printf ']}\n'
}
gen() { nx view workload "$1" --tenant demo --field instance.generation; say "$OUT"; }
# settled WHAT FROM: every t at generation 2 with one restart decision since FROM, converged, and a clean scan.
settled() {
	local what=$1 from=$2 w n badgen="" dbl="" notconv=""
	for w in t0 t1 t2 t3 t4 t5 t6 t7 t8 t9; do
		waitview 40 2 view workload $w --tenant demo --field instance.generation || badgen="$badgen $w=$(gen $w)"
	done
	for w in t0 t1 t2 t3 t4 t5 t6 t7 t8 t9; do
		waitconv $w demo 40 || notconv="$notconv $w"
		nx decisions --from "$from" --tenant demo --workload $w --controller controller:instances
		n=$(say "$OUT" | grep -c 'needs a new generation')
		[ "$n" = 1 ] || dbl="$dbl $w:$n"
	done
	if [ -z "$badgen" ]; then held "$what: every one of the ten workloads reached generation 2"; else bad "$what: not at generation 2:$badgen"; fi
	if [ -z "$dbl" ]; then held "$what: one restart decision for each"; else bad "$what: restart decisions per workload not one:$dbl"; fi
	if [ -z "$notconv" ]; then held "$what: every outcome converged"; else bad "$what: outcomes not converged:$notconv"; fi
	audit
	ok "$CODE" "$what: a scan afterwards decides nothing" "$(say "$OUT" | grep C0102 | head -2 | cut -c1-250)"
}
base() { # base DIR [FAULT [FLAGS...]]: a store with t0..t9 converged at generation 1 on the fake node
	local bd=$1 bf=${2:-}
	shift; [ $# -gt 0 ] && shift
	if [ -n "$bf" ]; then upf "$bf" "$bd" "$@" || exit 2; else up "$bd" "$@" || exit 2; fi
	set -- "$bd"
	tenant demo >/dev/null
	nx apply -f "$X/kind-note.json" --tenant demo
	ten 1 >"$W/ten1.json"; ten 2 >"$W/ten2.json"
	nx apply -f "$W/ten1.json" --tenant demo
	node "$1.f" ""
	local w
	for w in t0 t1 t2 t3 t4 t5 t6 t7 t8 t9; do waitconv $w demo 60 || { say "$w never converged"; exit 2; }; done
}

if [ -z "${SKIP01:-}" ] && [ -z "${ONLY4:-}" ]; then
say "== F0: the fault needs the test hooks"
mkdir -p "$W/f0"
NEXTGEN_TEST_CONTROLLER_FAULT="runtime:stall-feed:first:100000" "$NEXTGEN" server --dir "$W/f0" --tokens "$TOK" --secret-key "$W/f0.secrets.key" --time-scale "$SCALE" >>"$W/f0.out" 2>>"$W/f0.err" &
PID=$!; D=$W/f0
i=0; while [ ! -f "$D/nextgen.addr" ] && [ $i -lt 300 ]; do i=$((i + 1)); sleep 0.1; done
tenant demo >/dev/null
cs demo "$(P workload first "$(wl "[]" "[]")")"
node "$W/f0.f" ""
if waitconv first demo 20; then held "F0 without NEXTGEN_TEST_HOOKS=1 the stall-feed fault is ignored: first converged"; else bad "F0 a server without NEXTGEN_TEST_HOOKS=1 honoured NEXTGEN_TEST_CONTROLLER_FAULT"; fi
nx test crash "apply-after@1"
if [ "$CODE" != 0 ]; then held "F0 test crash is refused without the hooks: $(say "$OUT" | head -1 | cut -c1-120)"; else bad "F0 test crash was armed on a server without the hooks"; fi
stopfake; stop

say "== F1: ten workloads changed more than 1,024 entries after the feed stops"
base "$W/f1" "runtime:stall-feed:stallmark:1500"
FR=$(fig feed_resumes); FS=$(fig feed_scans); L0=$(last)
printf '{"changes": [{"op": "put", "kind": "note", "name": "stallmark", "fields": {"text": "the feed stops here"}}]}\n' >"$W/stallmark.json"
nx apply -f "$W/stallmark.json" --tenant demo
n=0; WROTE=0
until [ "$WROTE" -gt 1150 ] || [ $n -gt 12 ]; do
	n=$((n + 1))
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 16 --duration 2s --prefix "a$n" --dir "$D" >"$W/load.out" 2>&1
	L=$(last); WROTE=$((${L#*.} - ${L0#*.}))
done
note "F1 $WROTE entries written while the feed stood still, before the ten workloads change"
if [ "$WROTE" -gt 1450 ]; then note "F1 the stall ended before the ten changed (more than 1,450 entries): the case is void"; fi
LT=$(last)
nx apply -f "$W/ten2.json" --tenant demo
n=0
until [ "$WROTE" -gt 1600 ] || [ $n -gt 12 ]; do
	n=$((n + 1))
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 16 --duration 2s --prefix "b$n" --dir "$D" >"$W/load.out" 2>&1
	L=$(last); WROTE=$((${L#*.} - ${L0#*.}))
done
settled "F1" "$LT"
note "F1 feed_resumes $FR -> $(fig feed_resumes), feed_scans $FS -> $(fig feed_scans), invocations_reset $(fig invocations_reset); $(grep -h 'the change feed was closed' "$W/f1.out" "$W/f1.err" 2>/dev/null | head -1 | cut -d' ' -f2- | cut -c1-120)"
[ "$(fig feed_resumes)" -gt "$FR" ] && [ "$(fig feed_scans)" = "$FS" ] && held "F1 the feed was resumed, with no scan" || note "F1 the feed was not resumed without a scan: the case did not exercise the resume point"
stopfake; stop
fi

if [ -z "${ONLY4:-}" ]; then
say "== F2: kill -9 at the Kth entry after a changeset that changes ten workloads"
base "$W/f2"
stopfake; stop
for K in ${KS:-1 2 4 7 11 16}; do
	C=$W/f2k$K
	rm -rf "$C" "$C.f"; cp -R "$W/f2" "$C"; cp "$W/f2.secrets.key" "$C.secrets.key"; cp -R "$W/f2.f" "$C.f"
	up "$C" || exit 2
	node "$C.f" ""
	sleep 1
	LT=$(last)
	nx test crash "apply-after@$((K + 1))"
	nx apply -f "$W/ten2.json" --tenant demo
	i=0
	while kill -0 "$PID" 2>/dev/null && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
	# The server comes back on another port, so the node is started again against it.
	if kill -0 "$PID" 2>/dev/null; then note "K=$K: the server was not killed: fewer than $K entries followed"; else wait "$PID" 2>/dev/null; PID=""; stopfake; up "$C" || exit 2; node "$C.f" ""; fi
	settled "F2 K=$K" "$LT"
	stopfake; stop
	rm -rf "$C" "$C.f"
done

say "== F3: kill -9 while the feed stands still on the ten changes"
base "$W/f3"
stopfake; stop
upf "runtime:stall-feed:t0:100000" "$W/f3" || exit 2
node "$W/f3.f" ""
sleep 1
LT=$(last)
nx apply -f "$W/ten2.json" --tenant demo
sleep 1
note "F3 with the feed stopped, t0 is at generation $(gen t0)"
stopfake; kill9
up "$W/f3" || exit 2
node "$W/f3.f" ""
settled "F3" "$LT"
stopfake; stop
fi

say "== F4: the log no longer holds the feed's index: a reset"
base "$W/f4" "runtime:stall-feed:stallmark:1500" --log-segment-bytes 4096 --log-keep-bytes 1
FR=$(fig feed_resumes); FS=$(fig feed_scans); L0=$(last); K0=$(fig log_kept_first)
printf '{"changes": [{"op": "put", "kind": "note", "name": "stallmark", "fields": {"text": "the feed stops here"}}]}\n' >"$W/stallmark.json"
nx apply -f "$W/stallmark.json" --tenant demo
[ "$CODE" = 0 ] || { say "F4: stallmark refused: $OUT"; exit 2; }
sleep 0.5
grep -hq 'the change feed stops' "$W/f4.out" "$W/f4.err" || note "F4 the feed did not stop: the case is void"
n=0; WROTE=0
until [ "$WROTE" -gt 1150 ] || [ $n -gt 12 ]; do
	n=$((n + 1))
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 16 --duration 2s --prefix "c$n" --dir "$D" >"$W/load.out" 2>&1
	L=$(last); WROTE=$((${L#*.} - ${L0#*.}))
done
LT=$(last)
nx apply -f "$W/ten2.json" --tenant demo
nx snapshot
K1=$(fig log_kept_first)
note "F4 $WROTE entries while the feed stood still, then the ten change at ${LT#*.}+1, then a log snapshot: log_kept_first $K0 -> $K1 (the feed stands at about ${L0#*.})"
[ "$WROTE" -gt 1450 ] && note "F4 the stall ended before the ten changed: the case is void"
n=0
until [ "$WROTE" -gt 1600 ] || [ $n -gt 12 ]; do
	n=$((n + 1))
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 16 --duration 2s --prefix "d$n" --dir "$D" >"$W/load.out" 2>&1
	L=$(last); WROTE=$((${L#*.} - ${L0#*.}))
done
settled "F4" "$LT"
note "F4 feed_resumes $FR -> $(fig feed_resumes), feed_scans $FS -> $(fig feed_scans), invocations_reset $(fig invocations_reset)"
nx decisions --from "$LT" --tenant demo --workload t0 --controller controller:instances --cause
note "F4 t0's restart: $(say "$OUT" | grep 'cause:' | head -1 | sed 's/^ *//' | cut -c1-140)"
if [ "$(fig feed_scans)" -gt "$FS" ]; then held "F4 the feed could not be resumed and fell back to a scan ($(fig invocations_reset) invocations with a reset as their trigger)"; else note "F4 the feed did not fall back to a scan: the log still held its index, and the case shows a resume only"; fi
stopfake; stop
summary
