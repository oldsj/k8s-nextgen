#!/bin/bash
# Per-tenant write budgets, slice 1 (plans/write-budgets.md): the independent verifier's
# attacks on the usage figure. Each case prints HELD, BROKEN, NOT RUN or NOTE and one line of
# what it saw. It starts its own servers and one fake node on fresh stores, on this machine
# only, on loopback ports it picks, and stops them at the end.
#
#   NEXTGEN=/path/to/nextgen [NEXTGEN_WB_BASE=/path/to/older] [W=/empty/dir] bash verify/attack/write-budgets-slice1-attacks.sh
#   ONLY="log- scope-" ...   # only the groups whose names hold one of these words
#   TENANTS=2000 ...         # tenants of the cost case (default 2000)
#
# NEXTGEN_WB_BASE is a binary built from the commit before this slice; without it the old-
# cases are not run. It needs bash 3.2, python3 (standard library only, run with -I, for raw
# HTTP, timing, JSON and reading a copy of the stopped store's database) and perl; no jq or
# curl. write-budgets-slice1-helper.py sits beside it.
#
# Groups and cases:
#   log-    the figures are a function of the log: log-rejected log-agent log-approval
#           log-tenant-retire log-kills log-sum log-route log-rebuild log-kinds
#   old-    a store made before this slice (refused at start since the fix round): old-refused
#           old-written old-back old-rebuilt old-snapshot old-unclean old-mixed
#   scope-  who reads it: scope-own scope-same scope-time scope-cli scope-names scope-retired
#   rule-   the charge rule: rule-fourth
#   cost-   usage of the root over many tenants: cost-tenants cost-children
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PYH="python3 -I $HERE/write-budgets-slice1-helper.py"
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
BASE=${NEXTGEN_WB_BASE:-}
case $BASE in "" | /*) ;; *) BASE=$PWD/$BASE ;; esac
TENANTS=${TENANTS:-2000}
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/wb1-attack.XXXXXX")
	MADE=1
fi
mkdir -p "$W" && cd "$W" || exit 2
W=$(pwd -P)
D=$W/store
PID=""
FPID=""
LPID=""
PORT=""
say() { printf '%s\n' "$*"; }
cleanup() {
	[ -n "$LPID" ] && kill "$LPID" 2>/dev/null && wait "$LPID" 2>/dev/null
	[ -n "$FPID" ] && kill -CONT "$FPID" 2>/dev/null && kill -TERM "$FPID" 2>/dev/null && wait "$FPID" 2>/dev/null
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	[ -n "$MADE" ] && rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

held() { say "HELD    $1: $2"; }
broken() { say "BROKEN  $1: $2"; }
notrun() { say "NOT RUN $1: $2"; }
note() { say "NOTE    $1: $2"; }
wants() {
	[ -z "${ONLY:-}" ] && return 0
	local w
	for w in $ONLY; do case $1 in *"$w"*) return 0 ;; esac; done
	return 1
}
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }
rnd() { perl -e 'printf "%.2f\n", '"$1"' + rand('"$2"')'; }

# start BINARY [ARGS...]: a server on $D at the port in $PORT, with the test hooks on.
start() {
	local bin=$1 i=0
	shift
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$D" --listen "127.0.0.1:$PORT" --tokens "$W/tokens" --secret-key "$D.secrets.key" --time-scale 10 "$@" >>"$D.out" 2>>"$D.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { say "the server exited while starting: $(tail -3 "$D.err")"; exit 2; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 2; }
		sleep 0.1
	done
	ADDR=$(cat "$D/nextgen.addr")
}
kill9() {
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
stop() {
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
fake() {
	mkdir -p "$W/fake"
	"$BIN" fake run --server "http://127.0.0.1:$PORT" --node fake-w --token "$NODE" --dir "$W/fake" --time-scale 10 >>"$W/fake/log" 2>&1 &
	FPID=$!
}
stopfake() {
	[ -n "$FPID" ] || return 0
	kill -TERM "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
}
OUT=""
CODE=0
nt() {
	local tok=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
nx() { nt "$TOK" "$@"; }
at() {
	nx apply -f "$1" --tenant "$2"
	case $OUT in *committed*) ;; *) say "setup: apply $1 in $2 failed: $OUT"; exit 2 ;; esac
}
# share TENANT SHARE FIGURE: from a usage reply in $OUT.
share() {
	say "$OUT" | awk -v t="tenant $1 " -v s="  $2: " -v f="$3" '
		index($0, "tenant ") == 1 { in_t = (index($0, t) == 1); next }
		in_t && index($0, s) == 1 { sub(/^ *[a-z]+: /, ""); split($0, a, /[ ,]+/); print (f == "entries" ? a[1] : a[3]); found = 1; exit }
		END { if (!found) print 0 }'
}
still() { # wait until the log's last index has not moved for 2 s
	local prev="" n=0
	while :; do
		nx status --field last
		[ "$OUT" = "$prev" ] && return 0
		prev=$OUT
		n=$((n + 1))
		[ $n -gt 45 ] && return 1
		sleep 2
	done
}
# snap NAME: with the server stopped, the log as lines and a copy of the database.
snap() {
	rm -rf "$W/$1" && mkdir -p "$W/$1"
	cp "$D"/state.db* "$W/$1/"
	"$BIN" log read --dir "$D" >"$W/$1/log.json" 2>"$W/$1/log.err"
}
mk() { # mk NAME PARENT: a tenant, and its line in the map of paths to identities
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "%s", "fields": {"description": "attack"}}]}\n' "$1" >"$W/mk.json"
	at "$W/mk.json" "$2"
	nx get tenant "$1" --tenant "$2" --field id
	say "$2/$1 $OUT" >>"$W/map"
}
wl() { printf '{"changes": [{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37"}}]}\n' "$1" >"$W/$1.json"; }
tokenfor() { # tokenfor NAME TENANT: a read-only token below the root, once the server reads it
	local t n=0
	t=$("$BIN" token add --file "$W/tokens" --person "$1" --role admin --tenant "$2" | tail -1)
	until nt "$t" usage --tenant "$2" && [ "$CODE" = 0 ]; do
		n=$((n + 1))
		[ $n -gt 200 ] && { say "setup: the token of $1 for $2 is not read: $OUT"; exit 2; }
		sleep 0.1
	done
	say "$t"
}

TOK=$("$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1)
BOT=$("$BIN" token add --file "$W/tokens" --person owner --agent bot --role admin | tail -1)
ANN=$("$BIN" token add --file "$W/tokens" --person ann --role admin | tail -1)
BEN=$("$BIN" token add --file "$W/tokens" --person ben --role admin | tail -1)
NODE=$("$BIN" token add --file "$W/tokens" --node fake-w | tail -1)

if wants log- || wants scope- || wants rule-; then
	PORT=$($PYH port)
	start "$BIN"
	: >"$W/map"
	mk quiet root
	mk loop root
	mk kid root/quiet
	mk sub root/loop
	mk a root
	mk b root/a
	mk c root/a/b
	fake
	for n in w1 w2 w3 w4 w5 w6 r1 deep c-0 c-1 c-2 c-3; do wl $n; done
	at "$W/w1.json" quiet
	at "$W/deep.json" a/b/c
	at "$W/w1.json" quiet/kid
	at "$W/w1.json" loop/sub
	for n in c-0 c-1 c-2 c-3; do at "$W/$n.json" loop; done
fi

# ---- 1. the figures are a function of the log
if wants log-; then
	nx usage --tenant quiet
	N0=$(share root/quiet changes entries)
	printf '{"changes": [{"op": "put", "kind": "nosuchkind", "name": "x", "fields": {}}]}\n' >"$W/bad.json"
	nx apply -f "$W/bad.json" --tenant quiet
	REJ="exit $CODE $(say "$OUT" | head -1 | cut -c1-60)"
	nx usage --tenant quiet
	N1=$(share root/quiet changes entries)
	if [ "$N0" = "$N1" ] && [ "$CODE" = 0 ]; then held log-rejected "a changeset refused at plan time ($REJ) moves no figure: quiet's changes stay at $N1 entries"; else broken log-rejected "quiet's changes went from $N0 to $N1 entries over a rejected changeset ($REJ)"; fi

	nt "$BOT" apply -f "$W/w2.json" --tenant quiet
	nx usage --tenant quiet
	case $OUT in *"    owner via bot: 1 entries"*) held log-agent "an agent's changeset in quiet is charged under the agent: $(say "$OUT" | grep 'owner via bot' | sed 's/^ *//')" ;; *) broken log-agent "after an agent's changeset: $OUT" ;; esac

	nx usage --tenant quiet
	N1=$(share root/quiet changes entries)
	nx approve -f "$W/w3.json" --tenant quiet
	AP=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
	nx usage --tenant quiet
	N2=$(share root/quiet changes entries)
	nx apply --approval "$AP" --tenant quiet
	APC=$CODE
	nx usage --tenant quiet
	N3=$(share root/quiet changes entries)
	if [ -n "$AP" ] && [ $((N2 - N1)) = 1 ] && [ $((N3 - N2)) = 1 ] && [ "$APC" = 0 ]; then held log-approval "an approval is one entry in quiet's changes, and the changeset that applies it one more ($N1, $N2, $N3)"; else broken log-approval "approval $AP: quiet's changes entries $N1, then $N2, then $N3 (apply exit $APC)"; fi

	# A decision about a retiring object: a workload deleted while its instance runs.
	at "$W/r1.json" quiet
	sleep 2
	printf '{"changes": [{"op": "delete", "kind": "workload", "name": "r1"}]}\n' >"$W/del.json"
	at "$W/del.json" quiet
	printf '{"changes": [{"op": "delete", "kind": "tenant", "name": "c"}]}\n' >"$W/delt.json"
	nx apply -f "$W/delt.json" --tenant a/b
	case $OUT in *P0504*) notrun log-tenant-retire "a tenant cannot be deleted in this build ($(say "$OUT" | head -1 | cut -c1-70)...), so no tenant is retired within the window and no retired tenant's rows are read" ;; *) note log-tenant-retire "delete of tenant c: exit $CODE $OUT" ;; esac

	# The churn, with ten kill -9 at random moments and one at each apply crash point. After
	# each the server starts, by turns trusting the database as the kill left it (--db-check
	# off) and rebuilding it from the log (the default).
	NEXTGEN_TOKEN=$TOK "$BIN" load --tenant loop --churn 4 --every 2s --duration 45s --prefix c --dir "$D" >"$W/churn.out" 2>&1 &
	LPID=$!
	K=0
	MODES=""
	while [ $K -lt 10 ]; do
		sleep "$(rnd 0.4 2.2)"
		kill9
		K=$((K + 1))
		if [ $((K % 2)) = 1 ]; then start "$BIN" --db-check off; MODES="$MODES off"; else start "$BIN"; MODES="$MODES rebuild"; fi
	done
	POINTS=""
	for p in log-synced apply-before apply-mid apply-rows apply-after; do
		nx test crash "$p"
		n=0
		while kill -0 "$PID" 2>/dev/null; do
			n=$((n + 1))
			[ $n -gt 100 ] && break
			[ $((n % 10)) = 5 ] && nx apply -f "$W/w4.json" --tenant quiet
			sleep 0.1
		done
		if kill -0 "$PID" 2>/dev/null; then POINTS="$POINTS $p:not-hit"; else
			wait "$PID" 2>/dev/null
			PID=""
			POINTS="$POINTS $p:$(tail -1 "$D.err" | sed 's/^crash point //')"
			start "$BIN" --db-check off
		fi
	done
	wait "$LPID" 2>/dev/null
	LPID=""
	at "$W/w5.json" a/b/c
	note log-kills "ten kill -9 at random moments, restarted with --db-check$MODES; crash points hit:$POINTS; the churn ended with: $(tr '\n' ' ' <"$W/churn.out" | cut -c1-200)"
	sleep 3
	stopfake
	still || note log-sum "the log still moved 90 s after the fake node stopped"
	nx usage --tenant root --json
	say "$OUT" >"$W/usage-root.json"
	nx usage --tenant root
	say "$OUT" >"$W/usage-root.txt"
	nx status --field failed_entries
	FAILED=$OUT
	stop
	snap s1
	SUM1=$($PYH logsum "$W/s1/log.json" "$W/s1")
	case $SUM1 in SAME*) held log-sum "after the churn and the kills, store_usage equals the sum over log read by (tenant, share, actor): $SUM1" ;; *) broken log-sum "$SUM1" ;; esac
	note log-kinds "the entries summed, by type and where the rule puts them: $($PYH kinds "$W/s1/log.json" "$W/s1"); failed_entries $FAILED"
	API=$($PYH apicmp "$W/usage-root.json" "$W/s1" "$W/map")
	case $API in "TOTALS-SAME"*"ALL-LISTED") held log-route "usage --tenant root lists every tenant that has rows, three levels deep included, with the rows' totals: $(say "$API" | tr '\n' ' ')" ;; *) broken log-route "usage --tenant root against the rows: $(say "$API" | tr '\n' ' ')" ;; esac
	# A rebuild from the log, after a kill -9 of a quiet server.
	start "$BIN" --db-check off
	still
	nx usage --tenant root
	say "$OUT" | sed 1d >"$W/usage-before.body"
	kill9
	R0=$(grep -c "rebuilding" "$D.err")
	start "$BIN" --db-check rebuild
	R1=$(grep -c "rebuilding" "$D.err")
	nx usage --tenant root
	say "$OUT" | sed 1d >"$W/usage-rebuilt.body"
	stop
	snap s2
	SUM2=$($PYH logsum "$W/s2/log.json" "$W/s2")
	TXT="usage prints the same figures as before the kill"
	cmp -s "$W/usage-before.body" "$W/usage-rebuilt.body" || TXT="usage's text differs from before the kill: $(diff "$W/usage-before.body" "$W/usage-rebuilt.body" | head -4 | tr '\n' ' ')"
	case $SUM2 in
	SAME*) if [ "$R1" -gt "$R0" ]; then held log-rebuild "a rebuild from the log reaches rows equal to the log's sum, and $TXT: $SUM2"; else note log-rebuild "the start did not rebuild ($R0, $R1): $SUM2"; fi ;;
	*) broken log-rebuild "after a rebuild: $SUM2; $TXT" ;;
	esac
	start "$BIN"
	fake
fi

# ---- 2. scope
if wants scope-; then
	QUINN=$(tokenfor quinn quiet)
	KIM=$(tokenfor kim quiet/kid)
	perl -e 'print "a" x 6000' >"$W/long"
	U="/v1/usage?tenant="
	set -- "own=${U}root/quiet" "kid=${U}root/quiet/kid" \
		"missing=${U}root/nosuch" "sibling=${U}root/loop" "parent=${U}root" "sibkid=${U}root/loop/sub" \
		"deep=${U}root/a/b/c" "dotdot=${U}root/quiet/../loop" "dotdot2=${U}root/quiet/kid/../../loop" \
		"slash=${U}root/loop/" "bare=${U}loop" "upper=${U}ROOT/loop" "nul=${U}root/loop%00" \
		"newline=${U}root/quiet%0Aroot/loop" "prefix=${U}root/quietx" "long=${U}root/loop/$(cat "$W/long")" \
		"in-missing=${U}root/quiet/nosuch" "in-slash=${U}root/quiet/" "in-dotdot=${U}root/quiet/kid/.." \
		"in-nul=${U}root/quiet/%00" "in-long=${U}root/quiet/$(cat "$W/long")" \
		"get-sibling=/v1/object?tenant=root/loop&kind=workload&name=c-0" \
		"get-missing=/v1/object?tenant=root/nosuch&kind=workload&name=c-0" \
		"get-in-missing=/v1/object?tenant=root/quiet&kind=workload&name=nosuch"
	$PYH time "$ADDR" "$QUINN" 200 "$@" >"$W/scope-time" 2>&1
	say "scope: root/quiet's token, 200 interleaved requests each over one connection (name, answers, median us, p90 us, answer):"
	cut -c1-170 "$W/scope-time" | sed 's/^/        /'
	OWN=$(awk -F'\t' '$1=="own"||$1=="kid"{print $5}' "$W/scope-time" | cut -c1-3 | tr '\n' ' ')
	case $OWN in "200 200 ") held scope-own "the token reads its own tenant and the one below it: 200 for each" ;; *) broken scope-own "own and child: $OWN" ;; esac
	MISS=$(awk -F'\t' '$1=="missing"{print $5}' "$W/scope-time")
	diff=""
	for c in sibling parent sibkid deep dotdot dotdot2 slash bare upper nul newline prefix long in-missing in-slash in-dotdot in-nul in-long; do
		a=$(awk -F'\t' -v c="$c" '$1==c{print $2 "\t" $5}' "$W/scope-time")
		[ "$a" = "1	$MISS" ] || diff="$diff $c[$(say "$a" | cut -c1-60)]"
	done
	case $MISS in 404*H0101*) ;; *) diff="$diff missing:$MISS" ;; esac
	if [ -z "$diff" ]; then held scope-same "a sibling, the parent, the root, a sibling's child, a tenant three levels down another branch and every path trick give the missing tenant's answer, status and body: $MISS"; else broken scope-same "these differ from the missing tenant's answer ($MISS):$diff"; fi
	note scope-time "medians in us: usage of a sibling $(awk -F'\t' '$1=="sibling"{print $3}' "$W/scope-time"), of a missing tenant $(awk -F'\t' '$1=="missing"{print $3}' "$W/scope-time"), of a missing tenant below its own $(awk -F'\t' '$1=="in-missing"{print $3}' "$W/scope-time"), of its own $(awk -F'\t' '$1=="own"{print $3}' "$W/scope-time"); get of a sibling's workload $(awk -F'\t' '$1=="get-sibling"{print $3}' "$W/scope-time"), in a missing tenant $(awk -F'\t' '$1=="get-missing"{print $3}' "$W/scope-time"), a missing name in its own $(awk -F'\t' '$1=="get-in-missing"{print $3}' "$W/scope-time")"
	# By the command. A bare name is under the root.
	nt "$QUINN" usage --tenant nosuch
	MISSC="$CODE $OUT"
	diff=""
	for t in loop root loop/sub a/b/c "quiet/../loop" "loop/" "root/loop" "quiet/nosuch" "quiet/"; do
		nt "$QUINN" usage --tenant "$t"
		[ "$CODE $OUT" = "$MISSC" ] || diff="$diff $t[$CODE $(say "$OUT" | head -1 | cut -c1-50)]"
	done
	nt "$KIM" usage --tenant quiet
	[ "$CODE $OUT" = "$MISSC" ] || diff="$diff kim-on-its-parent[$CODE $(say "$OUT" | head -1 | cut -c1-50)]"
	nt "$KIM" usage --tenant quiet/kid
	[ "$CODE" = 0 ] || diff="$diff kim-on-its-own[$CODE]"
	nt "$QUINN" usage --tenant "$(cat "$W/long")"
	[ "$CODE $OUT" = "$MISSC" ] || diff="$diff long[$CODE $(say "$OUT" | head -1 | cut -c1-50)]"
	if [ -z "$diff" ]; then held scope-cli "by the command, each of those reads the missing tenant's words and exit code: $MISSC"; else broken scope-cli "by the command these differ from \"$MISSC\":$diff"; fi
	nt "$QUINN" usage --tenant quiet --json
	say "$OUT" >"$W/quinn.json"
	nt "$QUINN" get workload w1 --tenant quiet
	WR=$(say "$OUT" | grep writer | sed 's/^ *//' | cut -c1-40)
	note scope-names "root/quiet's token reads in its usage: $($PYH names "$W/quinn.json"). The people are the root's, and get of its own workload already shows them ($WR); the controllers' names are the release's"
	notrun scope-retired "no tenant can be retired in this build (P0504), so a retired child's name in usage could not be tried"
fi

# ---- 3. the charge rule
if wants rule-; then
	# Four actors write to one share of one tenant; the fourth by bytes is not named.
	at "$W/w6.json" quiet
	nt "$BOT" apply -f "$W/w6.json" --tenant quiet/kid
	nt "$ANN" apply -f "$W/w2.json" --tenant quiet/kid
	nt "$ANN" apply -f "$W/w3.json" --tenant quiet/kid
	nt "$BEN" apply -f "$W/w4.json" --tenant quiet/kid
	nx usage --tenant quiet/kid
	T=$(say "$OUT" | awk '/^  changes: /{c=1; next} /^  [a-z]+: /{c=0} c' | sed 's/^ *//' | tr '\n' ';')
	nx usage --tenant quiet/kid --json
	case $OUT in *'"others"'*) note rule-fourth "four actors wrote root/quiet/kid's changes; the reply names three and sums the rest, in text and in JSON, so the lightest writer's name is not in it: $T" ;; *) held rule-fourth "four writers in one share are each named: $T" ;; esac
fi

[ -n "$FPID" ] && stopfake
[ -n "$PID" ] && stop

# ---- 4. a store made before this slice. Since the fix round this build counts usage from the
# bootstrap only, and refuses at start (P0521) a store whose database has no usage tables.
# trystart BINARY [ARGS...]: like start, but a server that exits is not the script's end:
# returns 1 with its exit code in RC.
trystart() {
	local bin=$1 i=0
	shift
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$D" --listen "127.0.0.1:$PORT" --tokens "$W/tokens" --secret-key "$D.secrets.key" --time-scale 10 "$@" >>"$D.out" 2>>"$D.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		if ! kill -0 "$PID" 2>/dev/null; then
			wait "$PID" 2>/dev/null
			RC=$?
			PID=""
			return 1
		fi
		i=$((i + 1))
		[ $i -gt 300 ] && { say "the server neither served nor exited within 30 s"; exit 2; }
		sleep 0.1
	done
	ADDR=$(cat "$D/nextgen.addr")
	return 0
}
sums() { (cd "$D" && find . -type f ! -name LOCK | sort | while read -r f; do printf '%s %s\n' "$f" "$(cksum <"$f")"; done); }
payloads() { "$BIN" log read --dir "$D" 2>/dev/null | grep -c '"entry":'; }
lines() { "$BIN" log read --dir "$D" 2>/dev/null | wc -l | tr -d ' '; }
# refused NAME WHAT: start this build on $D and expect the P0521 refusal.
refused() {
	local n0
	n0=$(wc -l <"$D.err" 2>/dev/null || echo 0)
	if trystart "$BIN"; then
		nx usage --tenant root
		broken "$1" "$2: this build serves it; usage says \"$(say "$OUT" | sed -n 2p | cut -c1-60)\""
		stop
		return 1
	fi
	REF=$(tail -n +$((n0 + 1)) "$D.err" | grep '(P0521)' | head -1)
	if [ -n "$REF" ] && [ "$RC" != 0 ] && [ ! -f "$D/nextgen.addr" ]; then
		held "$1" "$2: refused at start, exit $RC, no address written: $(say "$REF" | cut -c1-150)"
		return 0
	fi
	broken "$1" "$2: exit $RC, address file $([ -f "$D/nextgen.addr" ] && echo written || echo absent), last lines: $(tail -n +$((n0 + 1)) "$D.err" | grep -v '^raft' | tail -2 | cut -c1-200)"
	return 1
}
if wants old-; then
	if [ -z "$BASE" ]; then notrun old- "NEXTGEN_WB_BASE is not set"; else
		for n in o1 o2 o3 o4; do wl $n; done
		# An older store, cleanly stopped: its database is trusted, and has no usage tables.
		D=$W/old
		PORT=$($PYH port)
		start "$BASE"
		for n in o1 o2 o3; do at "$W/$n.json" root; done
		stop
		sums >"$W/old.sums0"
		P0=$(payloads)
		L0=$(lines)
		refused old-refused "a store made by the older binary, cleanly stopped"
		sums >"$W/old.sums1"
		P1=$(payloads)
		L1=$(lines)
		CH=$(diff "$W/old.sums0" "$W/old.sums1" | sed -n 's/^> \(\.[^ ]*\) .*/\1/p' | tr '\n' ' ')
		if [ "$P0" = "$P1" ]; then
			note old-written "the refused start left the store's $P0 entries with a payload as they were, and wrote: log lines $L0 then $L1 (a new term's empty entry is appended before the refusal); files changed or new: ${CH:-none}"
		else
			broken old-written "the refused start changed the entries with a payload from $P0 to $P1"
		fi
		# The build that made it still opens it, as the refusal advises.
		if trystart "$BASE"; then
			nx list workload --tenant root
			case $OUT in *o1*o2*o3* | *o3*) held old-back "after the refusal the older binary starts on the store and lists its three workloads" ;; *) broken old-back "after the refusal the older binary serves but lists: $(say "$OUT" | head -3 | tr '\n' ' ')" ;; esac
			stop
		else
			broken old-back "after the refusal the older binary no longer starts on its own store: exit $RC, $(grep -v '^raft' "$D.err" | tail -1 | cut -c1-200)"
		fi
		# Its database deleted, with no log snapshot: rebuilt from the log's start by this
		# build, so the bootstrap makes the tables and every entry is charged.
		rm -f "$D"/state.db*
		if trystart "$BIN"; then
			nx usage --tenant root
			F1=$(say "$OUT" | sed -n 2p | cut -c1-28)
			say "$OUT" | sed 1d >"$W/old-r1.body"
			stop
			snap o1
			A1=$($PYH logsum "$W/o1/log.json" "$W/o1" first)
			start "$BIN" --db-check off
			kill9
			start "$BIN" --db-check rebuild
			nx usage --tenant root
			say "$OUT" | sed 1d >"$W/old-r2.body"
			stop
			start "$BIN"
			nx usage --tenant root
			say "$OUT" | sed 1d >"$W/old-r3.body"
			stop
			if cmp -s "$W/old-r1.body" "$W/old-r2.body" && cmp -s "$W/old-r1.body" "$W/old-r3.body"; then
				case $A1 in SAME*) held old-rebuilt "the older store with its database deleted is rebuilt from the log's start and served: \"$F1\"; its rows equal the whole log's sum ($A1); a second rebuild and a clean restart print the same figures" ;; *) broken old-rebuilt "served, \"$F1\", but against the whole log: $A1" ;; esac
			else
				broken old-rebuilt "two rebuilds of the older store disagree: $(diff "$W/old-r1.body" "$W/old-r2.body" | head -4 | tr '\n' ' ') $(diff "$W/old-r1.body" "$W/old-r3.body" | head -4 | tr '\n' ' ')"
			fi
		else
			note old-rebuilt "the older store with its database deleted is not served: exit $RC, $(grep -v '^raft' "$D.err" | tail -1 | cut -c1-200)"
		fi
		# A second older store with a log snapshot by the older binary, then killed: the
		# database is rebuilt from the snapshot, which has no usage tables.
		D=$W/old2
		PORT=$($PYH port)
		start "$BASE"
		at "$W/o1.json" root
		at "$W/o2.json" root
		nx snapshot
		SNAP=$(say "$OUT" | awk '{print $NF}' | tail -1)
		at "$W/o3.json" root
		kill9
		refused old-snapshot "an older store killed after a log snapshot at $SNAP by the older binary (its database rebuilt from the snapshot)"
		grep -q "rebuilt from snapshot $SNAP" "$D.out" || note old-snapshot "the start did not print that it rebuilt from snapshot $SNAP: $(grep -i 'rebuil' "$D.out" "$D.err" | tail -1 | cut -c1-160)"
		# A third, killed with no snapshot: rebuilt from the log's start, so it is served.
		D=$W/old3
		PORT=$($PYH port)
		start "$BASE"
		for n in o1 o2 o3; do at "$W/$n.json" root; done
		kill9
		if trystart "$BIN"; then
			nx usage --tenant root
			note old-unclean "an older store killed with no snapshot is served by this build (its database is rebuilt from the log's start): \"$(say "$OUT" | sed -n 2p | cut -c1-28)\". The same store cleanly stopped is refused: whether an older store is accepted depends on how it last stopped, not on its history; the figures served count from the bootstrap either way"
			stop
		else
			note old-unclean "an older store killed with no snapshot is refused too: exit $RC"
		fi
		# A store made by this build, then written by the older binary, which charges nothing,
		# then opened by this build again: the tables are there and count from the bootstrap.
		D=$W/mix
		PORT=$($PYH port)
		start "$BIN"
		at "$W/o1.json" root
		stop
		start "$BASE"
		at "$W/o2.json" root
		at "$W/o3.json" root
		stop
		if trystart "$BIN"; then
			nx usage --tenant root
			say "$OUT" | sed 1d >"$W/mix-before.body"
			MB=$(sed -n '3p' "$W/mix-before.body" | tr -s ' ')
			stop
			snap m1
			MS=$($PYH logsum "$W/m1/log.json" "$W/m1" | head -1)
			start "$BIN" --db-check off
			kill9
			start "$BIN" --db-check rebuild
			nx usage --tenant root
			say "$OUT" | sed 1d >"$W/mix-after.body"
			MA=$(sed -n '3p' "$W/mix-after.body" | tr -s ' ')
			stop
			if cmp -s "$W/mix-before.body" "$W/mix-after.body"; then held old-mixed "a store of this build written in between by the older binary prints the same usage before and after a rebuild"; else
				broken old-mixed "a store made by this build, then given two changesets by the older binary (same release, so it opens it), then opened by this build: served, counted from the bootstrap,$MB; against the log: ${MS%%;*}. After a rebuild:$MA. Two figures for one history, and no refusal"
			fi
		else
			held old-mixed "a store of this build written in between by the older binary is refused: exit $RC, $(grep '(P05' "$D.err" | tail -1 | cut -c1-160)"
		fi
	fi
fi

# ---- 5. cost
if wants cost-; then
	D=$W/big
	PORT=$($PYH port)
	start "$BIN"
	mkdir -p "$W/gen"
	$PYH tenants "$W/gen" "$TENANTS" 500
	for f in "$W"/gen/mk-*.json; do at "$f" root; done
	wl w1
	T0=$(ms)
	i=0
	while [ $i -lt "$TENANTS" ]; do printf 't%04d\n' $i; i=$((i + 1)); done |
		NEXTGEN_TOKEN=$TOK nice -n 19 xargs -P 3 -I{} "$BIN" approve -f "$W/w1.json" --tenant {} --dir "$D" >"$W/gen/applies.out" 2>&1
	T1=$(ms)
	nx usage --tenant root --json
	say "$OUT" >"$W/big.json"
	LISTED=$(grep -c '"tenant": "root/t[0-9]*"' "$W/big.json")
	$PYH time "$ADDR" "$TOK" 7 "root=/v1/usage?tenant=root" "one=/v1/usage?tenant=root/t0001" >"$W/big-time" 2>&1
	RT=$(awk -F'\t' '$1=="root"{printf "median %.0f ms, p90 %.0f ms, status %s", $3/1000, $4/1000, substr($5,1,3)}' "$W/big-time")
	ONE=$(awk -F'\t' '$1=="one"{printf "%.1f ms", $3/1000}' "$W/big-time")
	MADEN=$(grep -c '^approval ' "$W/gen/applies.out")
	case $RT in
	*"status 200") if [ "$LISTED" = "$TENANTS" ]; then held cost-tenants "$TENANTS tenants below the root, each charged one approval ($MADEN made, $((T1 - T0)) ms to write): usage --tenant root lists all $LISTED: $RT, a reply of $(wc -c <"$W/big.json" | tr -d ' ') bytes; one tenant's usage $ONE"; else broken cost-tenants "usage --tenant root lists $LISTED of $TENANTS charged tenants: $RT"; fi ;;
	*) broken cost-tenants "$TENANTS tenants below the root, each charged one approval ($MADEN made): usage --tenant root fails: $RT, $(head -1 "$W/big.json" | cut -c1-120); one tenant's usage $ONE" ;;
	esac
	# The same tree with a child tenant in each: twice the tenants to walk, the same charges
	# to list and one more changeset charged to each.
	i=0
	while [ $i -lt "$TENANTS" ]; do printf 't%04d\n' $i; i=$((i + 1)); done |
		NEXTGEN_TOKEN=$TOK nice -n 19 xargs -P 3 -I{} "$BIN" apply -f "$W/gen/kid.json" --tenant {} --dir "$D" >"$W/gen/kids.out" 2>&1
	KIDS=$(grep -c '^committed' "$W/gen/kids.out")
	$PYH time "$ADDR" "$TOK" 7 "root=/v1/usage?tenant=root" >"$W/big-time2" 2>&1
	RT2=$(awk -F'\t' '$1=="root"{printf "median %.0f ms, status %s", $3/1000, substr($5,1,120)}' "$W/big-time2")
	case $RT2 in *"status 200"*) held cost-children "with a child tenant in each ($KIDS made, $((TENANTS * 2)) tenants below the root): usage --tenant root answers: $(say "$RT2" | cut -c1-40)" ;; *) broken cost-children "with a child tenant in each ($KIDS made, $((TENANTS * 2)) tenants below the root, $TENANTS of them charged): usage --tenant root fails: $RT2. The route reads with the default budget, 10,000 rows and 2 s, and has no page" ;; esac
	stop
fi
say "done"
