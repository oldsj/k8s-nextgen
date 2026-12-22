#!/usr/bin/env bash
# lib.sh: sourced on the test VM, as root. The set-up is patterned on u_run of
# scripts/one-application.d/upgrade.sh (the same server and agent flags, the same test hook that
# holds a start between its pull and its unpack), without the gateway and the route: the
# workload is watched through a file on its Pinned volume, not through a page.
# RD is this script's own folder (UCHECK_DIR overrides it); the binary under test is RD/bin/nextgen.
RD=${UCHECK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
BIN=$RD/bin/nextgen
W=$RD/work
D=$W/main
A=$W/agent
TOK=$W/tokens
VG=ngucheck
T=uc
# shellcheck disable=SC2034 # read by setup.sh and attacks.sh
IMG_A=docker.io/library/busybox:1.36
say() { printf '%s\n' "$*"; }
now() { date +%s%3N; }
nx() { NEXTGEN_TOKEN=$(cat "$W/token.owner") "$BIN" "$@" --dir "$D" 2>&1; }
img_b() { cat "$W/img_b"; }

start_server() {
	NEXTGEN_TEST_HOOKS=1 setsid "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:7443 --progress-deadline 120s >>"$D.out" 2>>"$D.err" </dev/null &
	echo $! >"$W/server.pid"
	local i=0
	until [ -f "$D/nextgen.addr" ] && [ -f "$D/nextgen.tls-addr" ] && nx view workload app --tenant $T >/dev/null 2>&1 || [ $i -gt 100 ]; do
		i=$((i + 1))
		sleep 0.2
	done
	[ -f "$D/nextgen.tls-addr" ] || { say "server not ready: $(tail -3 "$D.err")"; return 1; }
}
start_agent() {
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_HOLD_UNPACK="$W/hold" NEXTGEN_TOKEN=$(cat "$W/token.node") setsid "$BIN" agent --server "https://$(cat "$D/nextgen.tls-addr")" --authority "$(cat "$W/pin")" \
		--node node-b --dir "$A" --image-cache "$W/images" --volume-group $VG >>"$A.out" 2>&1 </dev/null &
	echo $! >"$W/agent.pid"
}

# wl IMAGE MARK MODE GRACE [HOLD]: the workload's declaration. MODE term: the process exits on
# TERM; ign: it ignores TERM, so its stop takes its whole stop grace.
wl() {
	python3 -I - "$@" <<'EOF'
import json, sys
image, mark, mode, grace = sys.argv[1:5]
hold = sys.argv[5] if len(sys.argv) > 5 else ""
trap = 'trap "exit 0" TERM' if mode == "term" else 'trap "" TERM'
cmd = ('ID=$(head -c4 /dev/urandom | od -An -tx1 | tr -d " \\n"); V=$(busybox 2>&1 | head -1 | cut -d" " -f2); ' + trap +
       '; n=0; while :; do echo "$ID m$MARK $V $n" >> /data/log; n=$((n+1)); sleep 0.05; done')
f = {"image": image, "user": "1000", "stop_grace": grace + "s", "env": {"MARK": mark},
     "mounts": [{"volume": "appdata", "path": "/data"}], "command": ["sh", "-c", cmd]}
if hold:
    f["hold"] = hold
print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": "app", "fields": f}]}))
EOF
}
# ap IMAGE MARK MODE GRACE [HOLD]: apply it, and print when.
ap() {
	wl "$@" >"$W/wl.json"
	local o rc
	o=$(nx apply -f "$W/wl.json" --tenant $T --no-wait)
	rc=$?
	say "$(now) apply m$2 $(basename "$1" | cut -c1-24) $3 grace $4 ${5:+hold $5} rc=$rc $(printf '%s' "$o" | tail -1 | cut -c1-120)"
}
del() {
	printf '{"changes":[{"op":"delete","kind":"workload","name":"app"}]}' >"$W/del.json"
	local o rc
	o=$(nx apply -f "$W/del.json" --tenant $T --no-wait)
	rc=$?
	say "$(now) delete workload rc=$rc $(printf '%s' "$o" | tail -1 | cut -c1-120)"
}
vlog() { find "$A/volumes" -maxdepth 3 -name log 2>/dev/null | head -1; }
vdev() { ls /dev/$VG/* 2>/dev/null | head -1; }
# begin NAME: the file's and the agent log's lengths, and the sampler started.
begin() {
	NAME=$1
	LOG=$(vlog)
	L0=$(wc -l <"$LOG")
	AL0=$(wc -l <"$A.out")
	rm -f "$W/s.$NAME" "$W/s.$NAME.stop"
	setsid python3 -I "$RD/sampler.py" "$(vdev)" "$W/s.$NAME" "$LOG" >/dev/null 2>"$W/s.$NAME.err" </dev/null &
	SPID=$!
	sleep 0.7
	say "== $NAME begins $(now); the file has $L0 lines, the agent's log $AL0"
}
# since: the agent's log since begin.
since() { tail -n +$((AL0 + 1)) "$A.out"; }
# await PATTERN SECS [COUNT]: until the agent's log since begin has COUNT lines matching.
await() {
	local end=$(($(date +%s) + $2)) c=${3:-1}
	until [ "$(since | grep -c -E "$1")" -ge "$c" ]; do
		[ "$(date +%s)" -ge "$end" ] && { say "$(now) TIMEOUT waiting for $c of /$1/"; return 1; }
		sleep 0.05
	done
	say "$(now) saw /$1/"
}
# finish: the sampler stopped; the file and the samples read; the agent's log since begin.
finish() {
	touch "$W/s.$NAME.stop"
	wait $SPID 2>/dev/null
	say "-- $NAME ends $(now); the agent's log since it began:"
	since | cut -c1-200 | sed 's/^/   /'
	python3 -I "$RD/analyze.py" "$LOG" "$W/s.$NAME" $((L0 > 3 ? L0 - 3 : 0))
	say "runsc list now: $(runsc --root /run/nextgen/runsc list -quiet 2>/dev/null | tr '\n' ' '); findmnt: $(findmnt -rn -o TARGET,SOURCE -S "$(readlink -f "$(vdev)")" | tr '\n' ';')"
}
