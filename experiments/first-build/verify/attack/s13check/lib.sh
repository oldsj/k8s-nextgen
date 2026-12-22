# lib.sh: helpers for the s13check attack scripts. Sourced. Needs S13 (the scratch folder that
# holds bin/ng12, bin/ng13, bin/ng14) and W (a work folder). Servers on loopback, a fake node.
B=$S13/bin
DUMP=${DUMP:-$S13/scripts/dump.py}
PID="" NPID="" CODE=0 OUT=""
say() { printf '%s\n' "$*"; }
die() {
	say "FAIL: $*" >&2
	[ -n "$NPID" ] && kill -9 "$NPID" 2>/dev/null
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null
	exit 1
}
# start DIR BIN [server flags...]: a server on DIR; waits for its address file. Returns 1, with
# CODE its exit code, if it exits first.
start() {
	local dir=$1 bin=$2 i=0
	shift 2
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --listen 127.0.0.1:0 --tokens "$W/tokens" --secret-key "$W/secrets.key" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	until [ -f "$dir/nextgen.addr" ]; do
		if ! kill -0 "$PID" 2>/dev/null; then
			wait "$PID"
			CODE=$?
			PID=""
			return 1
		fi
		i=$((i + 1))
		[ $i -gt 300 ] && die "server not ready in 30 s: $(tail -3 "$dir.err")"
		sleep 0.1
	done
	return 0
}
stop() {
	[ -n "$PID" ] && { kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; }
	PID=""
}
stopnode() {
	[ -n "$NPID" ] && { kill -TERM "$NPID" 2>/dev/null; wait "$NPID" 2>/dev/null; }
	NPID=""
}
# nx DIR BIN ARGS...: the CLI against DIR's server with the owner's token; sets OUT and CODE.
nx() {
	local dir=$1 bin=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$(cat "$W/token.owner") "$bin" "$@" --dir "$dir" 2>&1)
	CODE=$?
}
must() {
	nx "$@"
	[ "$CODE" = 0 ] || die "nextgen ${*:3} exited $CODE: $OUT"
}
# fake DIR BIN ADIR [flags]: a fake node against DIR's server.
fake() {
	local dir=$1 bin=$2 adir=$3
	shift 3
	mkdir -p "$adir"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$W/token.node")" "$bin" fake run --server "http://$(cat "$dir/nextgen.addr")" --node fake-a --dir "$adir" \
		--script "web=listen:8080,logger=listen:8080,offw=listen:8080,exactw=listen:8080,held=listen:8080,bweb=listen:8080,latew=listen:8080,neww=listen:8080,done=exit:0" "$@" >>"$adir.log" 2>&1 &
	NPID=$!
}
# hashdir DIR: the SHA-256 of every file under DIR but state.db-shm, one a line.
hashdir() { (cd "$1" && find . -type f ! -name state.db-shm | LC_ALL=C sort | xargs shasum -a 256); }
# entries DIR BIN: the store's entries, one a line, without the term.
entries() { "$2" log read --dir "$1" --from 1 | grep '"entry":' | sed 's/"term":[0-9]*,//'; }
dump() { python3 -I "$DUMP" "$1/state.db" "$2"; }
# fields DIR BIN TAG: each volume's period, keep and its record's newest_at and due_ms.
fields() {
	local tv v t e k due at
	for tv in a/data a/logs a/exact a/off a/heldvol a/late b/bdata; do
		v=${tv#*/} t=${tv%/*}
		must "$1" "$2" get volume "$v" --tenant "$t" --field backup_every
		e=$OUT
		must "$1" "$2" get volume "$v" --tenant "$t" --field backup_keep
		k=$OUT
		nx "$1" "$2" get volume_backup "$v" --tenant "$t" --field due_ms
		due=$OUT
		nx "$1" "$2" get volume_backup "$v" --tenant "$t" --field newest_at
		at=$OUT
		say "$tv backup_every=$e backup_keep=$k newest_at=$at due_ms=$due"
	done
}
