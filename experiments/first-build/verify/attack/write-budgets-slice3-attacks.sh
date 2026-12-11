#!/bin/bash
# Per-tenant write budgets, slice 3, the tree (plans/write-budgets.md): the independent
# check's attacks. Each case prints HELD, BROKEN or NOTE and one line of what it saw. It
# starts its own servers on fresh stores, on this machine only, on loopback ports the server
# picks, and stops them at the end. No fake node and no older binary: every case is about
# admission and the levels of this build.
#
#   NEXTGEN=/path/to/nextgen [W=/empty/dir] bash verify/attack/write-budgets-slice3-attacks.sh
#   ONLY="shed fit-" ...        # only the cases whose names hold one of these words
#
# It needs bash 3.2, awk and perl; no jq, curl or python.
#
# Cases:
#   through      a tenant in debt writes through a child, and a grandchild, with no budget
#   shed-one     a tenant in debt gives a child a budget of 1 byte a minute, the child writes
#                one large entry, the budget is removed, and again: refusable bytes admitted
#                while the top is spent, against the top's bound
#   shed-many    the same with five children given 1 byte a minute each in one changeset
#   shed-full    the same with one child given the whole budget, which takes the parent's
#                allowance with it: each change then waits for the allowance
#   fit-multi    two children's budgets in one changeset that together do not fit
#   fit-insert   a child made with a budget that does not fit; one that takes all that is left
#   fit-below    a budget lowered below what the budgets under it hold
#   fit-deep     a grandchild's budget, set in a child with no budget, that does not fit the top
#   fit-race     two changesets at once, each fitting alone, that together do not fit
#   fit-approved a budget approved while it fits, applied when it no longer does
#   mint         a child's budget made, changed and removed over and over: no level is raised
#   sibling      a tenant with its own budget is not refused while the one above is spent
#   scope        a token on a tenant changes no budget beside or above it, nor its own
#   det-tree     budgets three deep made, lowered and removed, then kill -9 and a start
#   cost         one changeset gives 1,000 existing tenants a budget: how long its apply
#                takes, and what a put in another tenant waits meanwhile (a NOTE)
set -u
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
say() { printf '%s\n' "$*"; }
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/wb3-attack.XXXXXX")
	MADE=1
fi
mkdir -p "$W" && cd "$W" || exit 2
W=$(pwd -P)
D=""
PID=""
cleanup() {
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	[ -n "$MADE" ] && rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }
held() { say "HELD    $1: $2"; }
broken() { say "BROKEN  $1: $2"; }
note() { say "NOTE    $1: $2"; }
wants() {
	[ -z "${ONLY:-}" ] && return 0
	local w
	for w in $ONLY; do case $1 in *"$w"*) return 0 ;; esac; done
	return 1
}
kill9() {
	[ -n "$PID" ] || return 0
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
# fresh NAME: a new store and a server of this build on it.
fresh() {
	local i=0
	kill9
	D=$W/$1
	mkdir -p "$D"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$W/tokens" --secret-key "$D.secrets.key" --time-scale 10 >>"$D.out" 2>"$D.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { say "setup: the server exited on $1: $(tail -2 "$D.err")"; exit 2; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "setup: no server within 30 s on $1"; exit 2; }
		sleep 0.1
	done
}
OUT=""
CODE=0
nx() {
	OUT=$(NEXTGEN_TOKEN=$TOK "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
first() { say "$OUT" | head -1 | cut -c1-"${1:-200}"; }
ap() { # ap JSON TENANT [FILE]
	local f=${3:-$W/cs.json}
	say "$1" >"$f"
	nx apply -f "$f" --tenant "$2"
}
must() { has committed || { say "setup: $1: $OUT"; exit 2; }; }
mk() { # mk PARENT NAME...
	local p=$1 sep="" n js='{"changes": ['
	shift
	for n in "$@"; do
		js="$js$sep{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$n\", \"fields\": {\"description\": \"attack\"}}"
		sep=", "
	done
	ap "$js]}" "$p"
	must "tenants $* in $p"
}
bj() { say "{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$1\", \"fields\": {\"description\": \"attack\", \"write_budget\": $2}}"; }
# apw JSON TENANT: ap, sent again while the allowance refuses it, up to 20 s. WAITS counts
# those refusals over the whole run of a case.
WAITS=0
apw() {
	local n=0
	while :; do
		ap "$1" "$2"
		has "allowance for deletes and child budgets" || return 0
		WAITS=$((WAITS + 1))
		n=$((n + 1))
		[ $n -gt 100 ] && return 0
		sleep 0.2
	done
}
setb() { apw "{\"changes\": [$(bj "$2" "$3")]}" "$1"; } # setb PARENT NAME RATE
# many PREFIX N: a changeset of N workloads.
many() {
	local i=0 sep=""
	printf '{"changes": ['
	while [ $i -lt "$2" ]; do
		printf '%s{"op": "put", "kind": "workload", "name": "%s-%d", "fields": {"image": "docker.io/library/busybox:1.37"}}' "$sep" "$1" $i
		sep=", "
		i=$((i + 1))
	done
	printf ']}\n'
}
put() { ap "$(many "$1" "${3:-1}")" "$2"; } # put PREFIX TENANT [N]
# debt TENANT PREFIX N: puts of N workloads until one is refused.
debt() {
	local i=0
	while :; do
		put "$2$i" "$1" "$3"
		has "error[Q0102]" && return 0
		must "a put in $1"
		i=$((i + 1))
		[ $i -gt 400 ] && { say "setup: $1 is not refused after 400 puts"; exit 2; }
	done
}
# fig ASKED PATH FIGURE: a figure of PATH's budget from usage --tenant ASKED --json.
fig() {
	nx usage --tenant "$1" --json
	say "$OUT" | awk -v t="$2" -v f="\"$3\":" '
		/^      "tenant": / { cur = $2; gsub(/[",]/, "", cur) }
		cur == t && $1 == f { v = $2; gsub(/,/, "", v); print v; exit }'
}
# check: debug budgets on $D; its exit in CHKC, its output in $W/check.out.
CHKC=0
check() {
	"$BIN" debug budgets --dir "$D" >"$W/check.out" 2>&1
	CHKC=$?
}
# refusable TENANT_ID...: count and bytes (payload plus 1 KiB each) of the changesets in the
# log written in those tenants that hold a workload put, by reading the log's files.
logcs() {
	"$BIN" log read --dir "$D" >"$W/log.json" 2>/dev/null
}

TOK=$("$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1)
[ -n "$TOK" ] || { say "setup: token add printed no token"; exit 2; }
K120=122880
K90=92160
K60=61440
K30=30720

# ---- through: the gap slice 2 left
if wants through; then
	fresh through
	mk root p
	mk p kid
	mk p/kid g
	setb root p 600
	must "p's budget"
	debt p w 1
	put x p/kid
	A=$(first 220)
	R1=$CODE
	put y p/kid/g
	B=$(first 220)
	if [ "$R1" != 0 ] && [ "$CODE" != 0 ] && say "$A" | grep -q 'error\[Q0102\] tenant root/p ' && say "$B" | grep -q 'error\[Q0102\] tenant root/p '; then
		held through "with root/p in debt, a put in root/p/kid and one in root/p/kid/g, neither with a budget, are refused: $B"
	else
		broken through "with root/p in debt: in root/p/kid: $A; in root/p/kid/g: $B"
	fi
fi

# ---- shed: a debt left behind by a child's new level
# p has 120 KiB a minute and is spent. p's own changeset gives its child a budget (never
# refused by the changes level; charged to the allowance), the child's new level starts at 0
# and is above zero a millisecond later, so one entry of any size is admitted in the child;
# p then removes the child's budget, and the child's debt passes up to p. Again.
# chg JSON: p's own changeset of child budgets; while the allowance refuses it, wait and send
# it again, up to 20 s. REFUSED counts the refusals, LASTREF is the last.
REFUSED=0
LASTREF=""
chg() {
	local n=0
	while :; do
		ap "$1" p
		has committed && return 0
		REFUSED=$((REFUSED + 1))
		LASTREF=$(first 130)
		has "allowance for deletes and child budgets" || return 1
		n=$((n + 1))
		[ $n -gt 100 ] && return 1
		sleep 0.2
	done
}
shed() { # shed CASE CHILDREN RATE_EACH CYCLES
	local name=$1 nkids=$2 each=$3 cycles=$4 i k js sep ok=0
	REFUSED=0
	LASTREF=""
	fresh "$name"
	mk root p
	k=0
	js=""
	while [ $k -lt "$nkids" ]; do js="$js k$k"; k=$((k + 1)); done
	# shellcheck disable=SC2086
	mk p $js
	setb root p $K120
	must "p's budget"
	debt p w 100
	L0=$(fig p root/p level)
	R0=$(fig p root/p running)
	i=0
	while [ $i -lt "$cycles" ]; do
		js=""
		sep=""
		k=0
		while [ $k -lt "$nkids" ]; do js="$js$sep$(bj "k$k" "$each")"; sep=", "; k=$((k + 1)); done
		chg "{\"changes\": [$js]}"
		k=0
		while [ $k -lt "$nkids" ]; do
			put "s$i-$k" "p/k$k" 100
			has committed && ok=$((ok + 1))
			k=$((k + 1))
		done
		js=""
		sep=""
		k=0
		while [ $k -lt "$nkids" ]; do js="$js$sep$(bj "k$k" 0)"; sep=", "; k=$((k + 1)); done
		chg "{\"changes\": [$js]}"
		i=$((i + 1))
	done
	L1=$(fig p root/p level)
	R1=$(fig p root/p running)
	put after p
	AFTER=$(first 120)
	check
	TOPL=$(grep '^  as a top, root/p and every tenant below it: ' "$W/check.out" | tail -1)
	VIOL=$(grep -c '^violation' "$W/check.out")
	SPAN=$((R1 - R0))
	# What the top's budget allows over the span the cycles took, beyond a level already spent.
	ALLOW=$((K120 * SPAN / 60000))
	SAW="root/p at $K120 bytes a minute, spent (level $L0 bytes at running $R0 ms); $cycles cycles of: p gives $nkids child(ren) a budget of $each, each child puts 100 workloads, p removes the budget(s). In $SPAN ms of running time $ok of $((cycles * nkids)) such puts were admitted, about 120 KB each, where the budget refills $ALLOW bytes; p's budget changes were refused $REFUSED times and sent again (the last: ${LASTREF:-none}); p's level went from $L0 to $L1 bytes. debug budgets exit $CHKC, $VIOL violation lines; its top line: ${TOPL:-none}"
	# One entry for each level charged is the bound's own allowance: p's and each child's.
	if [ "$ok" -gt $((nkids + 1)) ] || [ "$CHKC" != 0 ]; then
		broken "$name" "$SAW"
	else
		held "$name" "$SAW"
	fi
	grep '^violation' "$W/check.out" | head -2 | cut -c1-400 | sed "s/^/        $name: /"
}
wants shed-one && shed shed-one 1 1 12
wants shed-many && shed shed-many 5 1 3
wants shed-full && shed shed-full 1 $K120 8

# ---- fit: P0605
if wants fit-; then
	fresh fit
	WAITS=0
	mk root team
	mk team a b c
	mk team/a x
	setb root team $K120
	must "team's budget"
	# fit-multi: b and c at 90 KiB each in one changeset.
	apw "{\"changes\": [$(bj b $K90), $(bj c $K90)]}" team
	M1=$(first 260)
	H1=$(fig team root/team held)
	# and a lowering with a raising that fits: c to 60 first, then c to 30 and b to 90 at once.
	setb team c $K60
	must "c at 60 KiB"
	apw "{\"changes\": [$(bj c $K30), $(bj b $K90)]}" team
	M2=$(first 120)
	H2=$(fig team root/team held)
	if say "$M1" | grep -q 'error\[P0605\]' && [ "${H1:-0}" = 0 ] && say "$M2" | grep -q committed && [ "$H2" = $K120 ]; then
		held fit-multi "b and c at 90 KiB each in one changeset under team's 120 KiB: $M1; then c lowered to 30 KiB and b raised to 90 KiB in one changeset is admitted, and the budgets below team hold $H2"
	else
		broken fit-multi "two at 90 KiB in one changeset: $M1 (held after: $H1); c to 30 and b to 90 at once: $M2 (held after: $H2)"
	fi
	# fit-below: team lowered under what b and c hold (120 KiB).
	setb root team $K90
	M3=$(first 260)
	B3=$(fig team root/team budget)
	if say "$M3" | grep -q 'error\[P0605\]' && [ "$B3" = $K120 ]; then
		held fit-below "team lowered to 90 KiB with 120 KiB held below it: $M3"
	else
		broken fit-below "team lowered to 90 KiB with 120 KiB held below: $M3; team's budget after: $B3"
	fi
	# fit-deep: b back to 0, so 30 KiB is held and 90 KiB is free; team/a has no budget and
	# sets its child x to 120 KiB, then to 90 KiB.
	setb team b 0
	must "b's budget removed"
	setb team/a x $K120
	M4=$(first 260)
	setb team/a x $K90
	M5=$(first 120)
	H5=$(fig team root/team held)
	O5=$(fig team root/team rate)
	if say "$M4" | grep -q 'error\[P0605\]' && say "$M4" | grep -q 'root/team ' && say "$M5" | grep -q committed && [ "$H5" = $K120 ] && [ "$O5" = 0 ]; then
		held fit-deep "team/a, with no budget, sets team/a/x to 120 KiB with 30 KiB held under team: $M4; at 90 KiB it is admitted, team holds $H5 below and its own rate is $O5"
	else
		broken fit-deep "team/a/x at 120 KiB: $M4; at 90 KiB: $M5; held $H5, team's own rate $O5"
	fi
	# fit-insert: a new child made with a budget, with nothing left; then x lowered to 60 KiB
	# and a new child made with the 30 KiB that is left, and one more with 1 byte.
	apw "{\"changes\": [$(bj n1 $K30)]}" team
	M6=$(first 260)
	setb team/a x $K60
	must "x lowered"
	apw "{\"changes\": [$(bj n2 $K30)]}" team
	M7=$(first 120)
	apw "{\"changes\": [$(bj n3 1)]}" team
	M8=$(first 260)
	H8=$(fig team root/team held)
	check
	if say "$M6" | grep -q 'error\[P0605\]' && say "$M7" | grep -q committed && say "$M8" | grep -q 'error\[P0605\]' && [ "$H8" = $K120 ] && [ "$CHKC" = 0 ]; then
		held fit-insert "(the allowance refused $WAITS of this store's budget changes, each sent again) a child made with 30 KiB when nothing is left: $M6; made with the 30 KiB that is left: admitted; one more at 1 byte: refused P0605; held $H8; debug budgets exit $CHKC"
	else
		broken fit-insert "made with 30 KiB, nothing left: $M6; with 30 KiB left: $M7; one more at 1 byte: $M8; held $H8; debug budgets exit $CHKC: $(grep '^violation' "$W/check.out" | head -1 | cut -c1-300)"
	fi
fi

# ---- fit-race: two changesets at once
# Twelve tops, each with a fresh allowance, one round each: a child's budget takes up to ten
# minutes of itself from its parent's allowance, so a second round under one top would be
# refused by the allowance and not by P0605.
if wants fit-race; then
	fresh race
	r=0
	names=""
	while [ $r -lt 12 ]; do names="$names t$r"; r=$((r + 1)); done
	# shellcheck disable=SC2086
	mk root $names
	say "{\"changes\": [$(bj a $K90)]}" >"$W/ra.json"
	say "{\"changes\": [$(bj b $K90)]}" >"$W/rb.json"
	r=0
	both=0
	over=0
	one=0
	p605=0
	while [ $r -lt 12 ]; do
		mk "t$r" a b
		setb root "t$r" $K120
		must "t$r's budget"
		NEXTGEN_TOKEN=$TOK "$BIN" apply -f "$W/ra.json" --tenant "t$r" --dir "$D" >"$W/ra.out" 2>&1 &
		P1=$!
		NEXTGEN_TOKEN=$TOK "$BIN" apply -f "$W/rb.json" --tenant "t$r" --dir "$D" >"$W/rb.out" 2>&1 &
		P2=$!
		wait $P1 $P2
		n=0
		grep -q committed "$W/ra.out" && n=$((n + 1))
		grep -q committed "$W/rb.out" && n=$((n + 1))
		[ $n = 2 ] && both=$((both + 1))
		[ $n = 1 ] && one=$((one + 1))
		cat "$W/ra.out" "$W/rb.out" | grep -q 'error\[P0605\]' && p605=$((p605 + 1))
		Hh=$(fig "t$r" "root/t$r" held)
		[ "${Hh:-0}" -gt $K120 ] && over=$((over + 1))
		r=$((r + 1))
	done
	check
	if [ $both = 0 ] && [ $over = 0 ] && [ $one = 12 ] && [ $p605 = 12 ] && [ "$CHKC" = 0 ]; then
		held fit-race "12 rounds, each under a fresh top at 120 KiB, of two changesets sent at once, one child at 90 KiB each: one admitted in $one rounds, both in $both, the other refused P0605 in $p605; debug budgets exit $CHKC"
	else
		broken fit-race "12 rounds: one admitted in $one, both in $both, P0605 in $p605, more than 120 KiB held after $over; debug budgets exit $CHKC; $(head -1 "$W/ra.out" | cut -c1-160); $(head -1 "$W/rb.out" | cut -c1-160)"
	fi
fi

# ---- fit-approved: a budget approved while it fits, applied when it no longer does
if wants fit-approved; then
	fresh approved
	mk root team
	mk team a b
	setb root team $K120
	must "team's budget"
	say "{\"changes\": [$(bj a $K90)]}" >"$W/appr.json"
	nx approve -f "$W/appr.json" --tenant team
	APPR=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
	AO=$(first 120)
	setb team b $K90
	must "b at 90 KiB"
	nx apply --approval "$APPR" --tenant team
	A1=$(first 240)
	Hh=$(fig team root/team held)
	check
	if [ -n "$APPR" ] && ! say "$A1" | grep -q committed && [ "$Hh" = $K90 ] && [ "$CHKC" = 0 ]; then
		held fit-approved "a at 90 KiB approved under team's 120 KiB, then b set to 90 KiB, then the approval applied: $A1; held below team after: $Hh"
	else
		broken fit-approved "the approval: ${APPR:-none} ($AO); applied after b took 90 KiB: $A1; held below team after: $Hh; debug budgets exit $CHKC"
	fi
fi

# ---- mint: no change of budgets raises a level in a budgeted subtree
if wants mint; then
	fresh mint
	WAITS=0
	mk root p
	mk p kid
	setb root p $K60
	must "p's budget"
	put w p 100
	must "a put in p"
	put w2 p 100
	must "a put in p"
	nx usage --tenant p --json
	S0=$(fig p root/p level)
	T0=$(fig p root/p running)
	i=0
	bad=""
	while [ $i -lt 8 ]; do
		setb p kid $K30
		has committed || bad="$bad make:$(first 60)"
		setb p kid 1
		has committed || bad="$bad lower:$(first 60)"
		setb p kid $K60
		has committed || bad="$bad raise:$(first 60)"
		setb p kid 0
		has committed || bad="$bad remove:$(first 60)"
		i=$((i + 1))
	done
	S1=$(fig p root/p level)
	T1=$(fig p root/p running)
	KID=$(fig p root/p/kid level)
	REFILL=$((K60 * (T1 - T0) / 60000 + 2))
	check
	if [ -z "$KID" ] && [ "$S1" -le $((S0 + REFILL)) ] && [ "$CHKC" = 0 ] && [ -z "$bad" ]; then
		held mint "32 changes of a child's budget under root/p (made at 30 KiB, lowered to 1 byte, raised to 60 KiB, removed, 8 times): p's level $S0 bytes before, $S1 after, where its rate refills at most $REFILL; the allowance refused $WAITS of the changes, each sent again; debug budgets exit $CHKC"
	else
		broken mint "p's level $S0 before, $S1 after 32 changes, refill at most $REFILL; the child's level after: ${KID:-none}; not admitted:${bad:- none}; debug budgets exit $CHKC: $(grep '^violation' "$W/check.out" | head -1 | cut -c1-300)"
	fi
fi

# ---- sibling: a budget of its own is not spent by the one above
if wants sibling; then
	fresh sibling
	mk root team
	mk team a c
	mk team/c deep
	setb root team $K120
	must "team's budget"
	setb team c $K60
	must "c's budget"
	debt team/a w 100
	put z team/c/deep
	Z=$(first 120)
	put q team
	Q=$(first 160)
	if say "$Z" | grep -q committed && say "$Q" | grep -q 'error\[Q0102\] tenant root/team '; then
		held sibling "team spent by team/a: a put in team/c/deep, below team/c's own budget, is admitted; one in team is refused"
	else
		broken sibling "team spent by team/a: a put in team/c/deep: $Z; one in team: $Q"
	fi
fi
# ---- scope: a token on a tenant sets no budget beside or above it
if wants scope; then
	fresh scope
	mk root team
	mk team a c
	setb root team $K120
	must "team's budget"
	setb team c $K60
	must "c's budget"
	TA=$("$BIN" token add --file "$W/tokens" --person ann --role admin --tenant team/a | tail -1)
	sleep 1
	OWNER=$TOK
	TOK=$TA
	n=0
	while :; do
		nx list workload --tenant team/a
		[ "$CODE" = 0 ] && break
		n=$((n + 1))
		[ $n -gt 100 ] && break
		sleep 0.2
	done
	LISTC=$CODE
	setb team c 0
	S1=$(first 140)
	setb team a $K60
	S2=$(first 140)
	setb root team 0
	S3=$(first 140)
	nx usage --tenant team
	S4=$(first 140)
	S4C=$CODE
	TOK=$OWNER
	Hc=$(fig team root/team/c budget)
	Ht=$(fig team root/team budget)
	Ha=$(fig team root/team/a budget)
	if [ "$LISTC" = 0 ] && [ "$Hc" = $K60 ] && [ "$Ht" = $K120 ] && [ -z "$Ha" ] && ! say "$S1$S2$S3" | grep -q committed; then
		held scope "a token on root/team/a: removing its sibling's budget: $S1; giving itself one: $S2; removing its parent's: $S3; the budgets after are team $Ht, c $Hc, a none. Its usage --tenant team exits $S4C: $S4"
	else
		broken scope "a token on root/team/a (its own list exits $LISTC): sibling's budget to 0: $S1; its own to 60 KiB: $S2; its parent's to 0: $S3; after: team ${Ht:-none}, c ${Hc:-none}, a ${Ha:-none}"
	fi
fi

# ---- det-tree: the tree's levels are a function of the log, across kill -9
if wants det-tree; then
	fresh det
	WAITS=0
	mk root p
	mk p k1 k2
	mk p/k1 g
	setb root p $K120
	must "p's budget"
	put w p 100
	setb p k1 $K60
	must "k1's budget"
	setb p/k1 g $K30
	must "g's budget"
	put w p/k1/g 50
	put w p/k1 50
	setb p k2 $K30
	must "k2's budget"
	setb p k1 $K30
	must "k1 lowered to what g holds"
	setb p/k1 g 0
	must "g's budget removed"
	setb p k1 0
	must "k1's budget removed"
	put w2 p/k1/g 20
	nx usage --tenant p --json
	say "$OUT" | grep -E '^ {6}"tenant"|^ {10}"(rate|budget|held)"' >"$W/det.before"
	kill9
	check
	C1=$CHKC
	V1=$(grep '^violation' "$W/check.out" | head -1 | cut -c1-300)
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$W/tokens" --secret-key "$D.secrets.key" --time-scale 10 >>"$D.out" 2>"$D.err" &
	PID=$!
	n=0
	while [ ! -f "$D/nextgen.addr" ] && [ $n -lt 300 ]; do sleep 0.1; n=$((n + 1)); done
	nx usage --tenant p --json
	say "$OUT" | grep -E '^ {6}"tenant"|^ {10}"(rate|budget|held)"' >"$W/det.after"
	check
	if [ "$C1" = 0 ] && [ "$CHKC" = 0 ] && [ -s "$W/det.before" ] && cmp -s "$W/det.before" "$W/det.after"; then
		held det-tree "budgets made three deep, lowered and removed, with writes between, then kill -9: debug budgets exit $C1 on the killed store and $CHKC after a start; each tenant's rate, budget and held are the same before and after ($(grep -c tenant "$W/det.before") budgets; the allowance refused $WAITS changes, each sent again)"
	else
		broken det-tree "debug budgets exit $C1 on the killed store ($V1) and $CHKC after a start; the budgets before and after: $(tr -s ' \n' ' ' <"$W/det.before") / $(tr -s ' \n' ' ' <"$W/det.after")"
	fi
fi
# ---- cost: one changeset that gives 1,000 existing tenants a budget
# The applier finds what the budgets below a tenant hold by reading every budgeted tenant's
# row, once for each existing tenant that gains a budget, inside the apply of the entry.
if wants cost; then
	fresh cost
	mk root p other
	for h in 0 1; do
		js=""
		sep=""
		k=0
		while [ $k -lt 500 ]; do
			js="$js$sep{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"c$h-$k\", \"fields\": {\"description\": \"attack\"}}"
			sep=", "
			k=$((k + 1))
		done
		ap "{\"changes\": [$js]}" p "$W/kids$h.json"
		must "500 tenants below p"
	done
	setb root p $K120
	must "p's budget"
	js=""
	sep=""
	for h in 0 1; do
		k=0
		while [ $k -lt 500 ]; do js="$js$sep$(bj "c$h-$k" 1)"; sep=", "; k=$((k + 1)); done
	done
	say "{\"changes\": [$js]}" >"$W/gain.json"
	put warm other
	M0=$(ms)
	put one other
	M1=$(ms)
	NEXTGEN_TOKEN=$TOK "$BIN" apply -f "$W/gain.json" --tenant p --dir "$D" >"$W/gain.out" 2>&1 &
	GP=$!
	sleep 0.3
	M2=$(ms)
	put two other
	M3=$(ms)
	OTHER=$(first 80)
	wait $GP
	M4=$(ms)
	GAIN=$(head -1 "$W/gain.out" | cut -c1-120)
	Hh=$(fig p root/p held)
	note cost "one changeset in root/p gives 1,000 existing tenants a budget of 1 byte a minute each: $GAIN, in about $((M4 - M2 + 300)) ms; held below p after: $Hh. A put in another tenant, root/other, took $((M1 - M0)) ms before it and $((M3 - M2)) ms when sent 300 ms into it ($OTHER)"
fi
kill9
