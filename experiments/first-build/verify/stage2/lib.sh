# Helpers for the stage 2 verifier's shell attacks (verify/REPORT-stage2.md). Sourced by each
# attack in this folder. Copied in spirit from scripts/stage2.sh, so an attack reads like a step
# of the script, but kept separate so the script itself is untouched.
#
# Every attack needs NEXTGEN (a built binary) and EX (examples/stage2). It works in
# WORK=$(mktemp -d), prints what it measured, prints BROKE: lines for claims that failed, and
# ends with "RESULT: the claim held" or "RESULT: the claim broke".
set -u
BIN=${NEXTGEN:?set NEXTGEN to the nextgen binary}
SCALE=${SCALE:-10}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/v2.XXXXXX")
D=$WORK/main
TOK=$WORK/tokens
LISTEN=""
URL=""
PID=""
FAKES=""
OK=1
PD=${PD:-8s}
EXTRA_FLAGS=${EXTRA_FLAGS:-}

say() { printf '%s\n' "$*"; }
broke() { OK=0; say "BROKE: $*"; }
result() {
	if [ "$OK" = 1 ]; then say "RESULT: the claim held"; else say "RESULT: the claim broke (see BROKE lines)"; fi
}
cleanup() {
	local p
	for p in $FAKES $PID; do
		kill -CONT "$p" 2>/dev/null
		kill -9 "$p" 2>/dev/null
	done
	wait 2>/dev/null
	[ "${KEEP:-0}" = 1 ] || rm -rf "$WORK"
}
trap cleanup EXIT
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
sleep_ms() { sleep "$(awk -v n="$1" 'BEGIN { printf "%.3f", n / 1000 }')"; }
secs() { awk -v n="$1" 'BEGIN { printf "%.1f", n / 1000 }'; }
die() { say "ABORT: $*"; say "work: $WORK"; KEEP=1; exit 1; }

serve() {
	local i=0
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --time-scale "$SCALE" --progress-deadline "$PD" $LISTEN $EXTRA_FLAGS >>"$D.out" 2>>"$D.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || die "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 600 ] && die "server not ready within 60 s"
		sleep 0.1
	done
	if [ -z "$LISTEN" ]; then
		LISTEN="--listen $(cat "$D/nextgen.addr")"
		URL="http://$(cat "$D/nextgen.addr")"
	fi
}
kill9() { kill -9 "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
stopserver() { kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }

setup() {
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	for n in a b c d e f g h; do
		t=$("$BIN" token add --file "$TOK" --node "fake-$n" | tail -1)
		eval "TOKEN_fake_$n=\$t"
	done
	serve
}

OUT=""
CODE=0
nx() {
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
field() { nx status --field "$1"; say "$OUT"; }
vf() { nx view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
nodef() { nx node "$1" --field "$2"; say "$OUT"; }
dec_count() { local from=$1; shift; nx decisions --from "$from" --count "$@"; say "$OUT"; }
tenant() { printf '{"changes": [{"op": "put", "kind": "tenant", "name": "%s", "fields": {}}]}\n' "$1" >"$WORK/t-$1.json"; nx apply -f "$WORK/t-$1.json" --tenant "${2:-root}"; [ "$CODE" = 0 ] || die "tenant $1: $OUT"; }
# wl NAME [FIELDS-JSON]: a workload put, with the script's usual fields.
wl() {
	local extra=${2:-}
	printf '{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3600"], "ready_within": "1s", "port": 8080%s}}' "$1" "${extra:+, $extra}"
}
# applyw TENANT CHANGE...: apply the given change objects in one changeset.
applyw() {
	local t=$1 f=$WORK/cs.$$.$RANDOM.json sep=""
	shift
	printf '{"changes": [' >"$f"
	for c in "$@"; do printf '%s\n%s' "$sep" "$c" >>"$f"; sep=","; done
	printf ']}\n' >>"$f"
	nx apply -f "$f" --tenant "$t"
}
waitfor() {
	local secs=$1 pat=$2 i=0 n
	shift 2
	n=$(awk -v s="$secs" 'BEGIN { printf "%d", s * 10 }')
	while :; do
		nx "$@"
		[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
		i=$((i + 1))
		[ $i -ge "$n" ] && return 1
		sleep 0.1
	done
}
FPID=""
fake() {
	local name=$1 dir=$2 script=$3 tok
	mkdir -p "$dir"
	tok=$(eval "printf '%s' \"\$TOKEN_$(say "$name" | tr - _)\"")
	"$BIN" fake run --server "$URL" --node "$name" --token "$tok" --dir "$dir" --script "$script" --time-scale "$SCALE" >>"$dir/log" 2>&1 &
	FPID=$!
	FAKES="$FAKES $FPID"
}
stopfake() { kill -CONT "$1" 2>/dev/null; kill -TERM "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
# decisions since FROM for one workload, by kind, as "kind:count ..."
bykind() {
	local from=$1 t=$2 w=$3 k s=""
	for k in placement instance outcome diagnosis; do s="$s $k:$(dec_count "$from" --tenant "$t" --workload "$w" --kind "$k")"; done
	say "$s"
}
