#!/bin/bash
# Per-tenant write budgets, slice 3, the fix round (plans/write-budgets.md, "Fix round"): the
# independent check's attack on the debt share's second choice, "a whole of zero or less has
# no share to give". Each case prints HELD or BROKEN and one line of what it saw. It starts
# its own server on a fresh store, on this machine only, on a loopback port the server picks,
# and stops it at the end.
#
#   NEXTGEN=/path/to/nextgen [W=/empty/dir] bash verify/attack/write-budgets-slice3-confirm.sh
#   ONLY="swap-first" ...
#
# It needs bash 3.2 and awk.
#
# The shape: team has 120 KiB a minute and its child c holds all of it, so team's own rate is
# 0. c is spent by its own puts. Then, in one changeset in team, c is lowered by 1 byte a
# minute and its sibling b is given that byte; 100 workloads are put in b; in one changeset
# b's budget is removed and c is raised again. P0605 lets both changesets through: together
# they add nothing to what is held below team. b's level is made under team while team's own
# rate is 0.
#
#   swap-first   the changeset names b before c
#   swap-last    the changeset names c before b
set -u
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
say() { printf '%s\n' "$*"; }
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/wb3-confirm.XXXXXX")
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
ap() {
	say "$1" >"$W/cs.json"
	nx apply -f "$W/cs.json" --tenant "$2"
}
# apw JSON TENANT: ap, sent again while the allowance refuses it, up to 20 s.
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
must() { has committed || { say "setup: $1: $OUT"; exit 2; }; }
tj() { say "{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$1\", \"fields\": {\"description\": \"attack\"}}"; }
bj() { say "{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$1\", \"fields\": {\"description\": \"attack\", \"write_budget\": $2}}"; }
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
fig() {
	nx usage --tenant "$1" --json
	say "$OUT" | awk -v t="$2" -v f="\"$3\":" '
		/^      "tenant": / { cur = $2; gsub(/[",]/, "", cur) }
		cur == t && $1 == f { v = $2; gsub(/,/, "", v); print v; exit }'
}

TOK=$("$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1)
[ -n "$TOK" ] || { say "setup: token add printed no token"; exit 2; }
K120=122880

swap() { # swap CASE ORDER CYCLES: ORDER is "bc" or "cb"
	local name=$1 order=$2 cycles=$3 i=0 ok=0 notc=0 give take last="" lvls=""
	WAITS=0
	fresh "$name"
	ap "{\"changes\": [$(tj team)]}" root
	must "team"
	ap "{\"changes\": [$(tj b), $(tj c)]}" team
	must "b and c"
	ap "{\"changes\": [$(bj team $K120)]}" root
	must "team's budget"
	apw "{\"changes\": [$(bj c $K120)]}" team
	must "c holds all of team's budget"
	# c is spent by its own puts.
	while :; do
		ap "$(many "w$i" 100)" team/c
		has "error[Q0102]" && break
		must "a put in team/c"
		i=$((i + 1))
		[ $i -gt 60 ] && { say "setup: team/c is not spent after 60 puts"; exit 2; }
	done
	C0=$(fig team root/team/c level)
	T0=$(fig team root/team level)
	R0=$(fig team root/team/c running)
	if [ "$order" = bc ]; then
		give="{\"changes\": [$(bj b 1), $(bj c $((K120 - 1)))]}"
		take="{\"changes\": [$(bj b 0), $(bj c $K120)]}"
	else
		give="{\"changes\": [$(bj c $((K120 - 1))), $(bj b 1)]}"
		take="{\"changes\": [$(bj c $K120), $(bj b 0)]}"
	fi
	i=0
	while [ $i -lt "$cycles" ]; do
		apw "$give" team
		has committed || { notc=$((notc + 1)); last=$(first 160); }
		lvls="$lvls $(fig team root/team/b level)"
		ap "$(many "s$i" 100)" team/b
		has committed && ok=$((ok + 1))
		apw "$take" team
		has committed || { notc=$((notc + 1)); last=$(first 160); }
		i=$((i + 1))
	done
	C1=$(fig team root/team/c level)
	T1=$(fig team root/team level)
	R1=$(fig team root/team/c running)
	"$BIN" debug budgets --dir "$D" >"$W/check.out" 2>&1
	CHKC=$?
	TOPL=$(grep '^  as a top, root/team and every tenant below it: ' "$W/check.out" | tail -1)
	SAW="team at $K120 bytes a minute, all of it held by team/c, which is spent (level $C0 bytes; team's own level $T0); $cycles cycles of one changeset that gives team/b 1 byte a minute and lowers team/c by 1 (order $order), a put of 100 workloads in team/b, and one changeset back: $ok of $cycles puts admitted in $((R1 - R0)) ms of running time, where the budget refills $((K120 * (R1 - R0) / 60000)) bytes; b's level after each gain:$lvls; $notc of the budget changesets were not committed (${last:-none}); the allowance refused $WAITS, each sent again; team's own level $T0 to $T1 bytes, c's $C0 to $C1. debug budgets exit $CHKC; its top line: ${TOPL:-none}"
	# One entry for each level charged is the bound's own: team's, b's and c's.
	if [ "$ok" -gt 2 ] || [ "$CHKC" != 0 ]; then
		say "BROKEN  $name: $SAW"
	else
		say "HELD    $name: $SAW"
	fi
	grep '^violation' "$W/check.out" | head -2 | cut -c1-400 | sed "s/^/        $name: /"
}
wants swap-first && swap swap-first bc 8
wants swap-last && swap swap-last cb 8
kill9
