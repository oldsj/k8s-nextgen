# lib.sh: helpers for the s012check attacks. Source it; set W (the work folder) first.
# HERE is this folder. NEXTGEN names a release 12 binary (B12); NEXTGEN_R11 a release 11
# binary (B11), needed only by a script that runs release 11 (a6.sh).
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
B12=${NEXTGEN:?set NEXTGEN to a release 12 binary}
B11=${NEXTGEN_R11:-}
SCALE=${SCALE:-10}
say() { printf '%s\n' "$*"; }
# start BIN DIR [LISTEN]: a server; PID in SPID; address in DIR/nextgen.addr
start() {
	local bin=$1 dir=$2 listen=${3:-127.0.0.1:0} i=0
	mkdir -p "$dir"
	[ -f "$dir/nextgen.addr" ] && mv "$dir/nextgen.addr" "$dir.addr.old"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=${BPERIOD:-4s} "$bin" server --dir "$dir" --listen "$listen" --tokens "$W/tokens" --secret-key "$dir.secrets.key" --time-scale "$SCALE" >>"$dir.out" 2>>"$dir.err" &
	SPID=$!
	until [ -f "$dir/nextgen.addr" ]; do
		kill -0 "$SPID" 2>/dev/null || { say "SERVER EXITED: $(tail -5 "$dir.err")"; return 1; }
		i=$((i + 1)); [ $i -gt 300 ] && { say "server not ready"; return 1; }
		sleep 0.1
	done
	echo "$SPID" >"$dir.pid"
}
stop() { kill -TERM "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; SPID=""; }
# nx ARGS: CLI against $D as owner with binary $CLI; OUT, CODE
nx() { OUT=$(NEXTGEN_TOKEN=${TOKEN:-$TOKEN_owner} "$CLI" "$@" --dir "$D" 2>&1); CODE=$?; }
ok() { nx "$@"; [ "$CODE" = 0 ] || { say "UNEXPECTED exit $CODE: nextgen $*: $OUT"; }; }
# fake BIN NAME PROTO [EXTRA...]: a fake node; pid in W/NAME.pid
fake() {
	local bin=$1 n=$2 proto=$3; shift 3
	mkdir -p "$W/$n"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$W/token.$n")" "$bin" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$n" --dir "$W/$n" \
		--script "$FSCRIPT" --time-scale "$SCALE" ${proto:+--protocol "$proto"} "$@" >>"$W/$n.log" 2>&1 &
	echo $! >"$W/$n.pid"
}
waitfor() { # waitfor SECS CMD...: until CMD succeeds
	local end=$((SECONDS + $1)); shift
	until "$@" >/dev/null 2>&1; do [ "$SECONDS" -ge "$end" ] && { say "TIMEOUT waiting: $*"; return 1; }; sleep 0.3; done
}
