#!/usr/bin/env bash
# The node link's checks (plans/node-link.md): one numbered step per slice. It needs bash 3.2
# and no jq or curl.
#
#   . ../local.env; export STAGE4_SSH="$TRIAL_SSH"; scripts/node-link.sh       # every step built
#   scripts/node-link.sh 0 1                                                    # only these steps
#
# Steps: 0 (N0, plain HTTP stays on loopback, and the tap's baseline), 1 (N1, the cluster's
# authority and the TLS listener), 2 (N2, the node's session over TLS, its proof bound to the
# connection) and 3 (N3, a node's token cannot bring a new key). `all`, or no argument, runs
# every step built.
#
# Where it runs (plans/node-link.md, "Where it runs"): on the laptop it builds the Linux binary
# for the host STAGE4_SSH names, runs go vet, copies this script, scripts/home-trial/backup.sh,
# scripts/stage2.sh and examples/stage2 (step 3.4) and the binary to /var/tmp/nextgen-node-link there, runs itself as root (directly or with
# `sudo -n`), copies the logs back to bin/node-link-logs (never the captures), and removes
# /var/tmp/nextgen-node-link, pass or fail. The host's name and addresses are never printed.
# With STAGE4_SSH unset it prints `SKIP node-link: <reason>` and exits 0 (1 with
# NODELINK_REQUIRE=1). It never uses the laptop's test VM.
#
# On the host, as root: it refuses a machine marked live (/etc/nextgen/live), and one where a
# nextgen server or agent already runs. Every store, root key and token file is under its work
# directory; /etc/nextgen is never touched. The real agent (step 0) turns forwarding on and
# adds the nft table inet nextgen and the link nextgen0 for the run; on every exit path the
# script kills what it started, runs `agent clean`, unmounts the agent's secrets ramfs,
# removes nextgen0 and runsc's state under /run/nextgen when the run made them (as
# scripts/home-trial/install.sh does; agent clean leaves them), and fails if forwarding, the
# table, nextgen0 or the uplink's accept_ra are not as they were.
# The image cache is a copy of /var/tmp/nextgen-images, which is only read. Every server runs
# with the store's read check (NEXTGEN_READ_CHECK); a nested read fails the run.
#
# What it assumes, beyond the plan:
#   - `debug tap --listen A --to B --out PREFIX [--addr-file F]` (NEXTGEN_TEST_HOOKS=1) prints
#     `accepted N from PEER` per connection and records connection N in PREFIX.N.c2s and
#     PREFIX.N.s2c.
#   - Plain http:// beyond loopback is refused by `status --server`, not `id`: `id` prints a new
#     identity and never dials (the plan's step 0.3 names `id`).
#   - A refusal names "loopback"; the server's names "--listen-tls" too.
#   - The server prints `cluster authority sha256:HEX (its certificate: PATH)` at each start,
#     `tls request METHOD PATH from PEER` for each request its TLS listener passes on, and
#     writes DIR/nextgen.tls-addr before DIR/nextgen.addr.
#   - `debug tls` (NEXTGEN_TEST_HOOKS=1) prints `version`, `group`, `suite`, `alpn`, `leaf`,
#     `authority`, `serial` and `pin` lines, then sends one `GET /`; a failed handshake prints
#     `handshake failed: ERROR`, and an alert from the control plane reads `remote error: tls:`.
#   - Step 1.3 backs up with scripts/home-trial/backup.sh and restores with `nextgen restore`,
#     as scripts/backup-drill.sh does.
#   - Step 2: the agent logs `untrusted control plane at URL: ERROR; retrying` for each
#     connection whose certificate does not chain to its pin, and `debug bind`
#     (NEXTGEN_TEST_HOOKS=1) prints `attack: refused CODE ...`, `attack, no binding: refused
#     CODE ...` and, with --control, `control: refused CODE ...`. Each step starts no agent
#     while another this script started runs: the agent's names are the machine's.
#   - Step 3: `fake run` prints `refused CODE MESSAGE` and `welcomed SESSION`, and exits 3 after
#     S0102. Step 3.4 runs `STEPS=5 NEXTGEN=BIN scripts/stage2.sh` on the host, which needs perl.
set -u

say() { printf '%s\n' "$*"; }
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RD=/var/tmp/nextgen-node-link
ALL="0 1 2 3"
STEPS=${*:-all}
[ "$STEPS" = all ] && STEPS=$ALL
for s in $STEPS; do
	case " $ALL " in *" $s "*) ;; *)
		say "usage: scripts/node-link.sh [all | STEP...], steps: $ALL" >&2
		exit 1
		;;
	esac
done

# --- On the laptop: build, copy, run on the host, fetch the logs, remove the copy. ---
if [ "${NODELINK_INSIDE:-0}" != 1 ]; then
	skip() {
		say "SKIP node-link: $*"
		[ "${NODELINK_REQUIRE:-0}" = 1 ] && exit 1
		exit 0
	}
	H=${STAGE4_SSH:-}
	[ -n "$H" ] || skip "STAGE4_SSH is not set (export it from experiments/local.env: the trial machine)"
	SSH="ssh -o BatchMode=yes -o ConnectTimeout=10"
	case $($SSH "$H" uname -m 2>/dev/null) in
	aarch64 | arm64) ARCH=arm64 ;;
	x86_64 | amd64) ARCH=amd64 ;;
	"") skip "the host named by STAGE4_SSH does not answer ssh" ;;
	*) skip "the host named by STAGE4_SSH is neither arm64 nor amd64" ;;
	esac
	BINL=$ROOT/bin/nextgen-linux-$ARCH
	say "building $BINL"
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... &&
		GOOS=linux GOARCH=$ARCH nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || {
		say "FAIL: go vet or go build" >&2
		exit 1
	}
	AS="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	remote_clean() {
		# Whatever the run left: its processes, the agent's names, the copy.
		$SSH "$H" "$AS \$S pkill -9 -f '^$RD/bin/nextgen ' 2>/dev/null; [ -x $RD/bin/nextgen ] && \$S $RD/bin/nextgen agent clean >/dev/null 2>&1; \$S umount /run/nextgen/secrets 2>/dev/null; [ -e $RD/nextgen0-absent-before ] && \$S ip link del nextgen0 2>/dev/null; \$S rm -rf $RD" ||
			say "the copy on the host could not be removed: remove $RD there by hand" >&2
	}
	trap 'say "interrupted"; remote_clean; exit 1' INT TERM
	{ tar -C "$ROOT" -cf - scripts/node-link.sh scripts/home-trial/backup.sh scripts/stage2.sh examples/stage2 |
		$SSH "$H" "$AS \$S rm -rf $RD; mkdir -p $RD/bin && tar -C $RD -xf -" &&
		$SSH "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL"; } || {
		say "FAIL: copying to the host named by STAGE4_SSH" >&2
		remote_clean
		exit 1
	}
	say "running steps $STEPS on the host named by STAGE4_SSH ($ARCH), in $RD"
	$SSH "$H" "$AS \$S env NODELINK_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=/var/tmp bash $RD/scripts/node-link.sh $STEPS"
	code=$?
	# The logs, never the captures (they hold the tokens and the marker) or a key.
	LOGS=$ROOT/bin/node-link-logs
	rm -rf "${LOGS:?}" && mkdir -p "$LOGS"
	$SSH "$H" "$AS cd $RD 2>/dev/null && \$S find . \\( -name '*.out' -o -name '*.err' -o -name log \\) -type f -print0 | \$S xargs -0 -r tar -cf -" 2>/dev/null |
		tar -C "$LOGS" -xf - 2>/dev/null
	remote_clean
	left=$($SSH "$H" "ls -d $RD 2>/dev/null; pgrep -af '^$RD/bin/nextgen ' 2>/dev/null; pgrep -af '^runsc .*/run/nextgen' 2>/dev/null")
	[ -z "$left" ] || {
		say "FAIL: left on the host: $left" >&2
		code=1
	}
	say "logs copied to $LOGS; $RD removed from the host"
	exit $code
fi

# --- On the host, as root. ---
[ -e /etc/nextgen/live ] && {
	say "FAIL: /etc/nextgen/live marks this machine live; the node link's checks do not run here" >&2
	exit 1
}
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || {
	say "FAIL: the node link's checks run as root on Linux" >&2
	exit 1
}
command -v runsc >/dev/null 2>&1 || {
	say "FAIL: no runsc (scripts/stage4-vm.sh setup installs it)" >&2
	exit 1
}
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && {
	say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2
	exit 1
}

mkdir -p "$RD"
# The copy is made by the ssh user; the work directory's parent is made root's, so no other
# user can put another directory in a path the run writes (scripts/home-trial/backup.sh checks).
chown 0:0 "$RD" && chmod 755 "$RD"
WORK=$(mktemp -d "$RD/work.XXXXXX")
BIN=$NEXTGEN
TOK=$WORK/tokens
NODE=node-a
STEP=""
PIDS=""
PASSED=0
export NEXTGEN_READ_CHECK=$WORK/nested-reads

step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' INT TERM
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
now_ms() { date +%s%3N; }

# The machine's network state as the agent changes it: compared before and after the run.
UPLINK=$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
netstate() {
	local ra=none
	[ -n "$UPLINK" ] && ra=$(cat "/proc/sys/net/ipv6/conf/$UPLINK/accept_ra" 2>/dev/null)
	printf 'ipv4 forwarding %s, ipv6 forwarding %s, nft table inet nextgen %s, link nextgen0 %s, accept_ra on %s %s' \
		"$(cat /proc/sys/net/ipv4/ip_forward)" "$(cat /proc/sys/net/ipv6/conf/all/forwarding)" \
		"$(nft list table inet nextgen >/dev/null 2>&1 && say present || say absent)" \
		"$(ip link show nextgen0 >/dev/null 2>&1 && say present || say absent)" "${UPLINK:-no uplink}" "$ra"
}
OWN=""
NET0=$(netstate)
RUN0=absent
[ -e /run/nextgen ] && RUN0=present
LINK0=present
ip link show nextgen0 >/dev/null 2>&1 || {
	LINK0=absent
	: >"$RD/nextgen0-absent-before" # tells the laptop's last-resort cleanup it may remove nextgen0
}
cleanup() {
	local code=$? p net
	trap - EXIT INT TERM
	for p in $PIDS; do
		kill -CONT "$p" 2>/dev/null
		kill -9 "$p" 2>/dev/null
	done
	wait 2>/dev/null
	say ""
	say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
	umount /run/nextgen/secrets 2>/dev/null
	# What agent clean leaves and the agent makes again at its next start, removed as
	# scripts/home-trial/install.sh removes it, and only when the run made it: the node's
	# address device, runsc's bind-mounted null-netns and its state directory.
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	rm -f "$RD/nextgen0-absent-before"
	# The logs are copied back to the laptop: the machine's own address is masked in them first.
	[ -n "${OWN:-}" ] && find "$WORK" \( -name '*.out' -o -name '*.err' -o -name log \) -type f -exec sed -i "s/$OWN/OWN-ADDRESS/g" {} + 2>/dev/null
	net=$(netstate)
	say "network before: $NET0"
	say "network after:  $net"
	if [ "$net" != "$NET0" ]; then
		say "FAIL: the machine's network state is not back as it was" >&2
		code=1
	fi
	if [ -s "$NEXTGEN_READ_CHECK" ]; then
		say "FAIL: a nested read of the store, by call site (the view held, then the read begun):" >&2
		sed -E 's/^.*holds a view opened at (.*) opens another read at ([^;]*);.*$/    \1  then  \2/' "$NEXTGEN_READ_CHECK" | sort -u >&2
		code=1
	fi
	if [ "$code" != 0 ] || [ "$PASSED" != 1 ]; then
		say "work directory: $WORK (removed with $RD when the run ends)"
		code=1
	fi
	exit $code
}
trap cleanup EXIT

OUT=""
CODE=0
# nx WANT ARGS...: a client command against the server in $D as the owner.
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
waitfor() {
	local secs=$1 pat=$2 i=0 n
	shift 2
	n=$((secs * 10))
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
		i=$((i + 1))
		[ $i -ge "$n" ] && fail "waited $secs s for /$pat/ from nextgen $*; last: $OUT"
		sleep 0.1
	done
}
# waitfile SECS FILE PID: until FILE is not empty, while PID runs.
waitfile() {
	local i=0
	while [ ! -s "$2" ]; do
		kill -0 "$3" 2>/dev/null || fail "process $3 exited before writing $2"
		i=$((i + 1))
		[ $i -gt $(($1 * 10)) ] && fail "$2 not written within $1 s"
		sleep 0.1
	done
}
# serve DIR [FLAGS...]: a server on DIR in the background, its pid in $SPID, once it listens.
serve() {
	local d=$1
	shift
	mkdir -p "$(dirname "$d")"
	rm -f "$d/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$d" --tokens "$TOK" --secret-key "$d.key" --progress-deadline 60s "$@" >>"$d.out" 2>>"$d.err" &
	SPID=$!
	PIDS="$PIDS $SPID"
	waitfile 30 "$d/nextgen.addr" "$SPID"
}
stop() {
	kill -TERM "$1" 2>/dev/null
	wait "$1" 2>/dev/null
}
# tap NAME LISTEN TO: a debug tap in the background, its address in $TAPADDR.
tap() {
	rm -f "$WORK/$1.addr"
	mkdir -p "$WORK/cap"
	NEXTGEN_TEST_HOOKS=1 "$BIN" debug tap --listen "$2" --to "$3" --out "$WORK/cap/$1" --addr-file "$WORK/$1.addr" >"$WORK/$1.out" 2>&1 &
	PIDS="$PIDS $!"
	waitfile 10 "$WORK/$1.addr" $!
	TAPADDR=$(cat "$WORK/$1.addr")
}
accepted() { grep -c '^accepted [0-9]* from ' "$WORK/$1.out"; }
logcount() {
	local n
	n=$(grep -c "^$2" "$1/log" 2>/dev/null)
	say "${n:-0}"
}
waitlog() {
	local i=0
	while [ "$(logcount "$2" "$4")" -lt "$3" ]; do
		i=$((i + 1))
		[ $i -ge $(($1 * 10)) ] && fail "waited $1 s for $3 log lines starting \"$4\" in $2/log: $(tail -5 "$2/log" 2>/dev/null)"
		sleep 0.1
	done
}
size() { cat "$@" 2>/dev/null | wc -c | tr -d ' '; }
# pinline DIR: the pin the server on DIR printed at its last start.
pinline() { sed -n 's/^cluster authority \(sha256:[0-9a-f]*\) .*/\1/p' "$1.out" | tail -1; }
probe() { NEXTGEN_TEST_HOOKS=1 "$BIN" debug tls --server "https://$1" --authority "$2" "${@:3}" 2>&1; }
# tlsreqs DIR: the requests the TLS listener of the server on DIR passed on.
tlsreqs() {
	local n
	n=$(grep -c '^tls request ' "$1.out" 2>/dev/null)
	say "${n:-0}"
}
field() { say "$OUT" | sed -n "s/^$1 //p"; }
# images: the image cache, a copy of /var/tmp/nextgen-images (only read), made once.
images() { [ -d "$WORK/images" ] || { [ -d /var/tmp/nextgen-images ] && cp -a /var/tmp/nextgen-images "$WORK/images"; }; }
# noagents: no agent this script started runs, and agent clean has removed what they ran. The
# agent's names (the nft table, nextgen0, the cgroups) are the machine's, so one runs at a time.
noagents() {
	local i=0
	pkill -9 -f "^$BIN agent " 2>/dev/null
	while pgrep -f "^$BIN agent " >/dev/null 2>&1; do
		i=$((i + 1))
		[ $i -gt 50 ] && fail "an agent did not exit after kill -9"
		sleep 0.1
	done
	"$BIN" agent clean >/dev/null 2>&1 || fail "agent clean failed"
}
# marked: the tenant nl, the secret marker (a random value, in $M and as the patterns $PATS)
# and the workload marked that mounts it, on the server in $D, once it converged.
marked() {
	printf '{"changes":[{"op":"put","kind":"tenant","name":"nl","fields":{"description":"made by scripts/node-link.sh"}}]}' >"$WORK/tenant.json"
	nx 0 apply -f "$WORK/tenant.json" --tenant root
	# The marker is never printed and never written by this script: it reaches the command
	# through a pipe. The node protocol carries a value as base64 in JSON, so it is looked for
	# raw and as base64 at each of the three alignments (scripts/secrets-node.sh).
	M="nextgen-node-link-marker-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
	PATS=$M
	local o t
	for o in 0 1 2; do
		t=${M:$o}
		PATS="$PATS
$(printf '%s' "${t:0:$((${#t} / 3 * 3))}" | base64 | tr -d '\n')"
	done
	nx 0 secret set marker value=- --tenant nl < <(printf '%s' "$M")
	printf '{"changes":[{"op":"put","kind":"workload","name":"marked","fields":{"image":"docker.io/library/busybox:1.37","command":["sh","-c","sleep 3600"],"secrets":[{"secret":"marker","field":"value","path":"/run/secrets/marker"}]}}]}' >"$WORK/marked.json"
	nx 0 apply -f "$WORK/marked.json" --tenant nl
	waitfor 90 '^converged$' view workload marked --tenant nl --field outcome.state
}

say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1), steps $STEPS"
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
# The machine's own address: the source of its default route. Never printed.
OWN=$(ip -4 route get 192.0.2.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)
mask() { sed "s/$OWN/OWN-ADDRESS/g"; }

if wants 0; then
	step "0. Plain HTTP stays on loopback, and the tap's baseline (N0)"
	[ -n "$OWN" ] && [ "${OWN#127.}" = "$OWN" ] || fail "the machine has no IPv4 address beyond loopback to test with"

	say "0.1 server --listen beyond loopback is refused, within 5 s, before anything is made"
	n=0
	for a in 0.0.0.0:0 '[::]:0' "$OWN:0" localhost:0; do
		n=$((n + 1))
		d=$WORK/refused$n
		label=$(say "$a" | mask)
		t0=$(now_ms)
		timeout 5 "$BIN" server --dir "$d" --tokens "$TOK" --secret-key "$d.key" --listen "$a" >"$d.out" 2>&1
		c=$?
		el=$(($(now_ms) - t0))
		{ [ "$c" != 0 ] && [ "$c" != 124 ]; } || fail "server --listen $label exited $c, want a refusal within 5 s: $(mask <"$d.out")"
		grep -q loopback "$d.out" && grep -q -- --listen-tls "$d.out" || fail "server --listen $label: the refusal names not both loopback and --listen-tls: $(mask <"$d.out")"
		[ ! -e "$d" ] && [ ! -e "$d.key" ] && [ ! -e "$d.lock" ] || fail "server --listen $label left $(ls -d "$d"* | tr '\n' ' ')"
		say "  $label: exit $c after $el ms, no store directory"
	done
	say "  the line: $(head -1 "$WORK/refused3.out" | mask)"

	say "0.2 127.0.0.1:0 and [::1]:0 start"
	D=$WORK/lo6
	serve "$D" --listen '[::1]:0'
	case $(cat "$D/nextgen.addr") in "[::1]:"*) ;; *) fail "the [::1] server listens on $(cat "$D/nextgen.addr")" ;; esac
	nx 0 status --field applied
	say "  [::1]:0 listened on $(cat "$D/nextgen.addr") and answered status (applied $OUT)"
	stop "$SPID"
	D=$WORK/main
	serve "$D" --listen 127.0.0.1:0
	MAINPID=$SPID
	SADDR=$(cat "$D/nextgen.addr")
	case $SADDR in "127.0.0.1:"*) ;; *) fail "the 127.0.0.1 server listens on $SADDR" ;; esac
	nx 0 status --field applied
	say "  127.0.0.1:0 listened on $SADDR and answered status (applied $OUT)"

	say "0.3 plain http:// beyond loopback is not dialled"
	tap own "$OWN:0" "$SADDR"
	P=${TAPADDR##*:}
	A0=$WORK/agent-refused
	timeout 10 "$BIN" agent --server "http://$OWN:$P" --node "$NODE" --token "$TOKEN_node" --dir "$A0" --image-cache "$WORK/images" >"$A0.out" 2>&1
	c=$?
	{ [ "$c" != 0 ] && [ "$c" != 124 ]; } || fail "the agent given http://OWN-ADDRESS:$P exited $c, want a refusal: $(mask <"$A0.out")"
	grep -q loopback "$A0.out" || fail "the agent's refusal does not name loopback: $(mask <"$A0.out")"
	say "  agent --server http://OWN-ADDRESS:$P: exit $c: $(mask <"$A0.out" | head -1)"
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner timeout 10 "$BIN" status --server "http://$OWN:$P" 2>&1)
	c=$?
	{ [ "$c" != 0 ] && [ "$c" != 124 ]; } || fail "status --server http://OWN-ADDRESS:$P exited $c, want a refusal: $(say "$OUT" | mask)"
	say "$OUT" | grep -q loopback || fail "the client's refusal does not name loopback: $(say "$OUT" | mask)"
	say "  status --server http://OWN-ADDRESS:$P: exit $c: $(say "$OUT" | mask | head -1)"
	sleep 0.5
	[ "$(accepted own)" = 0 ] || fail "the tap on the machine's own address accepted $(accepted own) connections, want 0: $(mask <"$WORK/own.out")"
	# The control: the same tap counts a connection that is made.
	(exec 3<>"/dev/tcp/$OWN/$P") 2>/dev/null
	i=0
	until [ "$(accepted own)" = 1 ]; do
		i=$((i + 1))
		[ $i -gt 50 ] && fail "the tap on the machine's own address did not count a plain connect: $(mask <"$WORK/own.out")"
		sleep 0.1
	done
	say "  the tap on OWN-ADDRESS:$P accepted 0 connections from the agent and the client; a plain connect is counted (1)"

	say "0.4 the baseline: through a tap on loopback, the token and a secret value cross in the clear"
	images
	tap base 127.0.0.1:0 "$SADDR"
	A=$WORK/agent
	mkdir -p "$A"
	"$BIN" agent --server "http://$TAPADDR" --node "$NODE" --token "$TOKEN_node" --dir "$A" --image-cache "$WORK/images" >>"$A.out" 2>&1 &
	PIDS="$PIDS $!"
	waitlog 15 "$A" 1 welcomed
	marked
	nx 0 view workload marked --tenant nl --field instance.node
	say "  the workload marked converged on $OUT; the agent dialled through the tap ($(accepted base) connections)"
	grep -qaF -- "$TOKEN_node" "$WORK"/cap/base.*.c2s || fail "the agent-to-control-plane capture does not hold the node's token"
	grep -qaF -- "$PATS" "$WORK"/cap/base.*.s2c || fail "the control-plane-to-agent capture does not hold the marker"
	say "  agent to control plane: $(size "$WORK"/cap/base.*.c2s) bytes, holding the node's token; control plane to agent: $(size "$WORK"/cap/base.*.s2c) bytes, holding the secret's marker"
	stop "$MAINPID"
fi

if wants 1; then
	step "1. The cluster's authority and the TLS listener (N1)"
	D=$WORK/c1
	serve "$D" --listen-tls 127.0.0.1:0
	C1=$SPID
	[ -s "$D/nextgen.tls-addr" ] || fail "nextgen.tls-addr was not written before nextgen.addr"
	TADDR=$(cat "$D/nextgen.tls-addr")
	KEYHASH=$(sha256sum <"$D.key" | cut -c1-64)

	say "1.1 nextgen authority prints the pin"
	PIN=$("$BIN" authority --dir "$D" --secret-key "$D.key" 2>&1)
	say "$PIN" | grep -Eqx 'sha256:[0-9a-f]{64}' || fail "nextgen authority printed: $PIN"
	[ "$(pinline "$D")" = "$PIN" ] || fail "the server's start line names $(pinline "$D"), and nextgen authority $PIN"
	say "  $PIN, the same as the server's start line"
	if command -v openssl >/dev/null 2>&1; then
		o=sha256:$(openssl x509 -in "$D/authority.pem" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | cut -c1-64)
		[ "$o" = "$PIN" ] || fail "openssl computes $o from authority.pem, and nextgen authority $PIN"
		say "  $(openssl version | cut -d' ' -f1-2) computes the same from authority.pem"
	else
		say "  SKIPPED: no openssl on this machine, so the pin was not compared with openssl's"
	fi
	OUT=$("$BIN" authority --dir "$WORK/none" --secret-key "$WORK/none.key" 2>&1)
	c=$?
	[ "$c" != 0 ] && [ ! -e "$WORK/none" ] && [ ! -e "$WORK/none.key" ] || fail "nextgen authority on a directory with no store exited $c, or made something: $OUT"
	say "  on a directory with no store: exit $c, nothing made"

	say "1.2 a restart keeps the pin; another root key gives another"
	stop "$C1"
	serve "$D" --listen-tls 127.0.0.1:0
	C1=$SPID
	TADDR=$(cat "$D/nextgen.tls-addr")
	[ "$(grep -c '^cluster authority ' "$D.out")" = 2 ] || fail "the server did not print its pin at each of two starts"
	[ "$(pinline "$D")" = "$PIN" ] || fail "after a restart the pin is $(pinline "$D"), not $PIN"
	OUT=$(probe "$TADDR" "$PIN") || fail "the probe after the restart: $OUT"
	[ "$(field pin)" = "$PIN" ] || fail "after the restart the probe saw $(field pin)"
	D2=$WORK/c2
	serve "$D2" --listen-tls 127.0.0.1:0
	C2=$SPID
	PIN2=$("$BIN" authority --dir "$D2" --secret-key "$D2.key" 2>&1)
	[ "$PIN2" = "$(pinline "$D2")" ] && say "$PIN2" | grep -Eqx 'sha256:[0-9a-f]{64}' || fail "the second cluster's pin: $PIN2, start line $(pinline "$D2")"
	[ "$PIN2" != "$PIN" ] || fail "another root key gave the same pin"
	say "  after a restart: $PIN, also as the probe sees it; another directory and root key: $PIN2"

	say "1.3 a backup, and a restore with the same root key, keep the pin"
	mkdir -p "$WORK/c1-agent"
	NEXTGEN_TOKEN=$TOKEN_owner bash "$RD/scripts/home-trial/backup.sh" --target "$WORK/backups" --dir "$D" --tokens "$TOK" \
		--agent-dir "$WORK/c1-agent" --secret-key "$D.key" --bin "$BIN" >"$WORK/backup.out" 2>&1 || fail "backup.sh: $(tail -3 "$WORK/backup.out")"
	B=$(ls -d "$WORK"/backups/nextgen-* | tail -1)
	R=$WORK/r1
	"$BIN" restore --from "$B" --secret-key "$D.key" --dir "$R/server" --tokens "$R/tokens" >"$WORK/restore.out" 2>&1 || fail "restore: $(tail -3 "$WORK/restore.out")"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$R/server" --tokens "$R/tokens" --secret-key "$D.key" --listen-tls 127.0.0.1:0 >>"$R/server.out" 2>>"$R/server.err" &
	RP=$!
	PIDS="$PIDS $RP"
	waitfile 60 "$R/server/nextgen.addr" "$RP"
	grep -qs '"held": *true' "$R/server/restored" || fail "the restored control plane is not held"
	[ "$(pinline "$R/server")" = "$PIN" ] || fail "the restored control plane's pin is $(pinline "$R/server"), not $PIN"
	OUT=$(probe "$(cat "$R/server/nextgen.tls-addr")" "$PIN") || fail "the probe of the restored control plane: $OUT"
	[ "$(field pin)" = "$PIN" ] || fail "the restored control plane's probe saw $(field pin)"
	say "  the restored control plane, held, printed $PIN, and a probe with that pin is welcomed"
	stop "$RP"

	say "1.4 the handshake"
	n0=$(tlsreqs "$D")
	OUT=$(probe "$TADDR" "$PIN")
	c=$?
	[ "$c" = 0 ] || fail "the probe exited $c: $OUT"
	for want in "version TLS1.3" "group 4589" "suite TLS_AES_128_GCM_SHA256" "leaf ecdsa-p384 ecdsa-with-SHA384" "pin $PIN"; do
		say "$OUT" | grep -qx -- "$want" || fail "the probe did not print \"$want\": $(say "$OUT" | tr '\n' ';')"
	done
	say "$OUT" | grep -qx "authority ecdsa-p384 ecdsa-with-SHA384" && say "$OUT" | grep -qx "alpn http/1.1" || fail "the probe: $(say "$OUT" | tr '\n' ';')"
	[ "$(tlsreqs "$D")" = $((n0 + 1)) ] || fail "the probe's request was not logged once (before $n0, now $(tlsreqs "$D"))"
	say "$OUT" | sed 's/^/  /'
	say "  the control plane logged the probe's one request"

	say "1.5 downgrades are refused with an alert, and reach nothing"
	n1=$(tlsreqs "$D")
	e1=$(grep -c 'TLS handshake error' "$D.err")
	for a in "--groups X25519" "--groups X25519MLKEM768,CurveP384" "--max-version 1.2"; do
		# shellcheck disable=SC2086
		OUT=$(probe "$TADDR" "$PIN" $a)
		c=$?
		[ "$c" != 0 ] || fail "the probe with $a was welcomed: $OUT"
		say "$OUT" | grep -q '^handshake failed: remote error: tls: ' || fail "the probe with $a did not fail on the control plane's alert: $OUT"
		say "  $a: exit $c: $OUT"
	done
	sleep 0.3
	[ "$(tlsreqs "$D")" = "$n1" ] || fail "the control plane logged a request after a downgraded handshake"
	say "  the control plane logged no request, and $(($(grep -c 'TLS handshake error' "$D.err") - e1)) refused handshakes:"
	grep 'TLS handshake error' "$D.err" | tail -3 | sed 's/^.*TLS handshake error from [^ ]* /    /'

	say "1.6 another cluster's pin is refused, naming both"
	OUT=$(probe "$TADDR" "$PIN2")
	c=$?
	[ "$c" != 0 ] || fail "the probe with another cluster's pin was welcomed: $OUT"
	say "$OUT" | grep -qF -- "$PIN" && say "$OUT" | grep -qF -- "$PIN2" || fail "the refusal does not name both fingerprints: $OUT"
	sleep 0.3
	[ "$(tlsreqs "$D")" = "$n1" ] || fail "the control plane logged a request from a client that refused it"
	say "  exit $c: $OUT"

	say "1.7 the leaf is renewed at two-thirds of its life (here 30 s)"
	D3=$WORK/c3
	serve "$D3" --listen-tls 127.0.0.1:0 --tls-leaf-life 30s
	T0=$(date +%s) # the first leaf was issued before the address was written
	C3=$SPID
	A3=$(cat "$D3/nextgen.tls-addr")
	P3=$(pinline "$D3")
	OUT=$(probe "$A3" "$P3") || fail "the first probe: $OUT"
	s1=$(field serial)
	sleep 25
	OUT=$(probe "$A3" "$P3") || fail "the probe 25 s later: $OUT"
	s2=$(field serial)
	[ -n "$s1" ] && [ "$s1" != "$s2" ] || fail "two probes 25 s apart saw the same leaf $s1"
	[ "$(field pin)" = "$P3" ] || fail "the renewed leaf chains to $(field pin), not $P3"
	while [ "$(date +%s)" -lt $((T0 + 32)) ]; do sleep 0.5; done
	OUT=$(probe "$A3" "$P3") || fail "the probe after the first leaf expired: $OUT"
	s3=$(field serial)
	[ "$s3" != "$s1" ] || fail "after its expiry the first leaf $s1 is still served"
	say "  leaf $s1, then 25 s later $s2 under the same authority; $(($(date +%s) - T0)) s after the start, past the first leaf's end, the probe is welcomed (leaf $s3)"
	stop "$C3"

	say "1.8 authority.pem holds no key, and the root key is unchanged"
	grep -q 'PRIVATE KEY' "$D/authority.pem" && fail "authority.pem holds a private key"
	[ "$(grep -c '^-----BEGIN ' "$D/authority.pem")" = 1 ] && grep -q '^-----BEGIN CERTIFICATE-----$' "$D/authority.pem" || fail "authority.pem is not one certificate"
	[ "$(sha256sum <"$D.key" | cut -c1-64)" = "$KEYHASH" ] || fail "the root key file changed"
	say "  authority.pem: one CERTIFICATE block, mode $(stat -c %a "$D/authority.pem"), no PRIVATE KEY; the root key's SHA-256 is as at the first start"
	stop "$C1"
	stop "$C2"
fi

if wants 2; then
	step "2. The node's session over TLS, its proof bound to the connection (N2)"
	noagents
	images
	D=$WORK/t
	TKEY=$D.key
	serve "$D" --listen-tls 127.0.0.1:0
	TPID=$SPID
	TADDR=$(cat "$D/nextgen.tls-addr")
	PIN=$(pinline "$D")
	say "$PIN" | grep -Eqx 'sha256:[0-9a-f]{64}' || fail "the server printed no pin: $(head -3 "$D.out")"
	# agent2 DIR URL TOKEN: the real agent with the pin, in the background, its pid in $APID.
	agent2() {
		mkdir -p "$1"
		"$BIN" agent --server "$2" --authority "$PIN" --node "$NODE" --token "$3" --dir "$1" --image-cache "$WORK/images" >>"$1.out" 2>&1 &
		APID=$!
		PIDS="$PIDS $APID"
	}
	killagent() {
		kill -9 "$APID" 2>/dev/null
		wait "$APID" 2>/dev/null
	}
	hashes() { sha256sum "$1/key" "$1/incarnation" 2>/dev/null | cut -c1-64 | tr '\n' ' '; }
	nodef() {
		nx 0 node "$NODE" --field "$1"
		say "$OUT"
	}

	say "2.1 the capture: the agent's session through a tap is TLS, and holds nothing in the clear"
	tap tls 127.0.0.1:0 "$TADDR"
	A=$WORK/tagent
	TOK1=$TOKEN_node
	agent2 "$A" "https://$TAPADDR" "$TOK1"
	waitlog 20 "$A" 1 welcomed
	marked
	nx 0 view workload marked --tenant nl --field instance.node
	[ "$OUT" = "$NODE" ] || fail "marked runs on $OUT, not $NODE"
	sleep 6 # a ping and a report or two more after the convergence
	n=0
	for f in "$WORK"/cap/tls.*.c2s "$WORK"/cap/tls.*.s2c; do
		[ -e "$f" ] || fail "no capture from the tap: $(cat "$WORK/tls.out")"
		[ -s "$f" ] || continue
		[ "$(head -c2 "$f" | od -An -tx1 | tr -d ' \n')" = 1603 ] || fail "$(basename "$f") does not start with a TLS handshake record: $(head -c8 "$f" | od -An -tx1)"
		n=$((n + 1))
	done
	c2s=$(size "$WORK"/cap/tls.*.c2s)
	s2c=$(size "$WORK"/cap/tls.*.s2c)
	[ "$c2s" -gt 4096 ] && [ "$s2c" -gt 4096 ] || fail "the captures hold $c2s bytes from the agent and $s2c to it, want more than 4 KiB each"
	grep -qaF -- "$TOK1" "$WORK"/cap/tls.* && fail "a capture holds the node's token"
	grep -qaF -- "$PATS" "$WORK"/cap/tls.* && fail "a capture holds the secret's marker"
	for w in 'PRIVATE KEY' nextgen-node Authorization; do
		grep -qaF -- "$w" "$WORK"/cap/tls.* && fail "a capture holds \"$w\""
	done
	say "  welcomed through the tap ($(accepted tls) connections); marked converged on $NODE with the secret"
	say "  agent to control plane $c2s bytes, control plane to agent $s2c bytes; all $n capture files start 16 03 (a TLS handshake record); none holds the token, the marker (raw or base64), PRIVATE KEY, nextgen-node or Authorization"
	# The workload is retired, so the restores below find no instance to adopt or start.
	nx 0 get workload marked --tenant nl --field id
	MID=$OUT
	nx 0 delete workload marked --tenant nl
	waitfor 30 '^retired$' get --id "$MID" --field state

	say "2.2 a wrong control plane: another cluster's TLS listener, with the first cluster's pin"
	DI=$WORK/impostor
	serve "$DI" --listen-tls 127.0.0.1:0
	IPID=$SPID
	IADDR=$(cat "$DI/nextgen.tls-addr")
	PINI=$(pinline "$DI")
	[ -n "$PINI" ] && [ "$PINI" != "$PIN" ] || fail "the impostor's pin is $PINI, the cluster's $PIN"
	killagent
	h0=$(hashes "$A")
	[ -n "$h0" ] || fail "the agent's key and incarnation files are missing"
	u0=$(logcount "$A" "untrusted control plane")
	agent2 "$A" "https://$IADDR" "$TOK1"
	waitlog 40 "$A" $((u0 + 3)) "untrusted control plane"
	killagent
	grep '^untrusted control plane' "$A/log" | tail -n +$((u0 + 1)) >"$WORK/untrusted"
	while IFS= read -r l; do
		case $l in *"$PIN"*) ;; *) fail "a failure does not name the pin $PIN: $l" ;; esac
		case $l in *"$PINI"*) ;; *) fail "a failure does not name the impostor's authority $PINI: $l" ;; esac
	done <"$WORK/untrusted"
	[ "$(tlsreqs "$DI")" = 0 ] || fail "the impostor logged $(tlsreqs "$DI") requests: $(grep '^tls request' "$DI.out" | head -3)"
	[ "$(hashes "$A")" = "$h0" ] || fail "the agent's key or incarnation changed while it dialled the impostor"
	grep -q '^refused' "$WORK/untrusted" && fail "the agent was refused by the impostor"
	say "  $(wc -l <"$WORK/untrusted" | tr -d ' ') failures, each naming both, as: $(head -1 "$WORK/untrusted" | sed "s|$IADDR|IMPOSTOR|")"
	say "  the impostor logged no request ($(grep -c 'TLS handshake error' "$DI.err") refused handshakes); the agent's key and incarnation are unchanged"
	stop "$IPID"
	nw=$(($(logcount "$A" welcomed) + 1))
	agent2 "$A" "https://$TADDR" "$TOK1"
	waitlog 20 "$A" "$nw" welcomed

	say "2.3 a replayed hello: a proof made with one TLS connection's binding, sent on another"
	key0=$(nodef key)
	inc0=$(nodef incarnation)
	OUT=$(NEXTGEN_TEST_HOOKS=1 "$BIN" debug bind --server "https://$TADDR" --authority "$PIN" --token "$TOK1" --node "$NODE" --dir "$A" --control 2>&1)
	c=$?
	say "$OUT" | grep -q '^attack: refused S0109 ' || fail "debug bind, the attack: $OUT"
	say "$OUT" | grep -q '^attack, no binding: refused S0109 ' || fail "debug bind, the attack with no binding: $OUT"
	say "$OUT" | grep -q '^control: refused S0108 ' || fail "debug bind, the control (a correct proof on its own connection, while the agent's is open): $OUT"
	[ "$c" = 0 ] || fail "debug bind exited $c: $OUT"
	[ "$(nodef key)" = "$key0" ] && [ "$(nodef incarnation)" = "$inc0" ] || fail "the node's key or incarnation changed: $(nodef key) $(nodef incarnation)"
	say "$OUT" | sed 's/^/  /'
	say "  the node's key and incarnation are unchanged"

	say "2.4 a downgrade on the node route's listener"
	n1=$(tlsreqs "$D")
	OUT=$(probe "$TADDR" "$PIN" --groups X25519)
	c=$?
	[ "$c" != 0 ] || fail "the probe offering X25519 was welcomed: $OUT"
	say "$OUT" | grep -q '^handshake failed: remote error: tls: ' || fail "the probe offering X25519 did not fail on the control plane's alert: $OUT"
	[ "$(tlsreqs "$D")" = "$n1" ] || fail "the control plane logged a request after a downgraded handshake"
	say "  --groups X25519: exit $c: $OUT"

	say "2.5 removal over TLS"
	"$BIN" token remove --file "$TOK" --node "$NODE" >/dev/null || fail "token remove --node $NODE"
	nx 0 node remove "$NODE"
	i=0
	while kill -0 "$APID" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 600 ] && fail "the agent did not exit within 60 s of the node's removal: $(tail -5 "$A/log")"
		sleep 0.1
	done
	wait "$APID"
	code=$?
	[ "$code" = 3 ] || fail "the agent exited $code, want 3: $(tail -5 "$A/log")"
	grep -q '^refused S0110' "$A/log" || fail "no refused S0110: $(tail -5 "$A/log")"
	grep -q '^stopped [0-9]* instances' "$A/log" || fail "the agent did not log stopped: $(tail -5 "$A/log")"
	[ ! -e "$A/key" ] && [ ! -e "$A/incarnation" ] || fail "the agent's key or incarnation file is still there"
	say "  $(grep '^refused S0110' "$A/log" | tail -1 | cut -c1-120)"
	say "  $(grep '^stopped [0-9]* instances' "$A/log" | tail -1); exit 3; the key and incarnation files are gone"
	TOK2=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
	[ -n "$TOK2" ] || fail "token add --node printed no token"
	nw=$(($(logcount "$A" welcomed) + 1))
	agent2 "$A" "https://$TADDR" "$TOK2"
	waitlog 20 "$A" "$nw" welcomed
	key1=$(nodef key)
	[ -n "$key1" ] && [ "$key1" != "$key0" ] || fail "the node's key did not change: $key1"
	inc1=$(nodef incarnation)
	say "  a new token: welcomed with a new key, $key1"

	say "2.6 restore, the node kept: the same agent and pin, welcomed without joining again"
	mkdir -p "$WORK/t-agent-none"
	NEXTGEN_TOKEN=$TOKEN_owner bash "$RD/scripts/home-trial/backup.sh" --target "$WORK/tbackups" --dir "$D" --tokens "$TOK" \
		--agent-dir "$WORK/t-agent-none" --secret-key "$TKEY" --bin "$BIN" >"$WORK/tbackup.out" 2>&1 || fail "backup.sh: $(tail -3 "$WORK/tbackup.out")"
	B=$(ls -d "$WORK"/tbackups/nextgen-* | tail -1)
	killagent
	stop "$TPID"
	h1=$(hashes "$A")
	R=$WORK/tr1
	"$BIN" restore --from "$B" --secret-key "$TKEY" --dir "$R/server" --tokens "$R/tokens" --node-kept "$NODE" >"$WORK/trestore1.out" 2>&1 || fail "restore: $(tail -3 "$WORK/trestore1.out")"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$R/server" --tokens "$R/tokens" --secret-key "$TKEY" --listen-tls 127.0.0.1:0 >>"$R/server.out" 2>>"$R/server.err" &
	RP=$!
	PIDS="$PIDS $RP"
	waitfile 60 "$R/server/nextgen.addr" "$RP"
	[ "$(pinline "$R/server")" = "$PIN" ] || fail "the restored control plane's pin is $(pinline "$R/server"), not $PIN"
	nw=$(($(logcount "$A" welcomed) + 1))
	agent2 "$A" "https://$(cat "$R/server/nextgen.tls-addr")" "$TOK2"
	waitlog 30 "$A" "$nw" welcomed
	D=$R/server
	[ "$(nodef key)" = "$key1" ] && [ "$(nodef incarnation)" = "$inc1" ] || fail "after the restore the node's key or incarnation is $(nodef key) $(nodef incarnation), not $key1 $inc1"
	[ "$(hashes "$A")" = "$h1" ] || fail "the agent's key or incarnation file changed at the restore"
	say "  the restored control plane (pin $PIN) welcomed the agent; the node's key and incarnation are as before"
	killagent
	stop "$RP"

	say "2.7 restore, the node lost: the old token is refused; a token added afterwards, with a new key, is welcomed"
	R=$WORK/tr2
	"$BIN" restore --from "$B" --secret-key "$TKEY" --dir "$R/server" --tokens "$R/tokens" --node-lost "$NODE" >"$WORK/trestore2.out" 2>&1 || fail "restore: $(tail -3 "$WORK/trestore2.out")"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$R/server" --tokens "$R/tokens" --secret-key "$TKEY" --listen-tls 127.0.0.1:0 >>"$R/server.out" 2>>"$R/server.err" &
	RP=$!
	PIDS="$PIDS $RP"
	waitfile 60 "$R/server/nextgen.addr" "$RP"
	RADDR=$(cat "$R/server/nextgen.tls-addr")
	r0=$(grep -c 'A0100' "$A/log")
	w0=$(logcount "$A" welcomed)
	agent2 "$A" "https://$RADDR" "$TOK2"
	i=0
	until [ "$(grep -c 'A0100' "$A/log")" -gt "$r0" ]; do
		i=$((i + 1))
		[ $i -gt 200 ] && fail "the old token was not refused within 20 s: $(tail -3 "$A/log")"
		sleep 0.1
	done
	killagent
	[ "$(logcount "$A" welcomed)" = "$w0" ] || fail "the agent with the old token was welcomed"
	[ "$(hashes "$A")" = "$h1" ] || fail "the agent's key or incarnation changed when its token was refused"
	say "  the old token: $(grep 'A0100' "$A/log" | tail -1 | cut -c1-200)"
	TOK3=$("$BIN" token add --file "$R/tokens" --node "$NODE" | tail -1)
	[ -n "$TOK3" ] || fail "token add --node printed no token"
	noagents
	A2=$WORK/tagent2
	agent2 "$A2" "https://$RADDR" "$TOK3"
	waitlog 30 "$A2" 1 welcomed
	D=$R/server
	key2=$(nodef key)
	[ -n "$key2" ] && [ "$key2" != "$key1" ] || fail "the node's key after the lost node's new token is $key2, the old $key1"
	say "  a token added after the restore, a new agent directory: welcomed with a new key, $key2"
	killagent
	stop "$RP"
	noagents

	say "2.8 the protocol's pins"
	OUT=$("$BIN" debug protocol --check 2>&1) || fail "debug protocol --check: $OUT"
	say "$OUT" | grep -Eqx 'ok sha256:[0-9a-f]{64}' || fail "debug protocol --check printed: $OUT"
	say "  $OUT"
fi

if wants 3; then
	step "3. A node's token cannot bring a new key (N3)"
	# Fake nodes over TLS, against a control plane at time scale 10: the session expires 3 s
	# after the node was last heard, and after a restart a recorded node is waited for 6.5 s.
	EXP=3
	GRACE=7
	D=$WORK/k
	serve "$D" --listen-tls 127.0.0.1:0 --time-scale 10
	KPID=$SPID
	KADDR=$(cat "$D/nextgen.tls-addr")
	KPIN=$(pinline "$D")
	N3=nl-a
	# fakek DIR TOKEN: a fake node $N3 over https:// with the pin, its pid in $FPID, its lines in DIR/log.
	fakek() {
		mkdir -p "$1"
		"$BIN" fake run --server "https://$KADDR" --authority "$KPIN" --node "$N3" --token "$2" --dir "$1" --time-scale 10 >>"$1/log" 2>&1 &
		FPID=$!
		PIDS="$PIDS $FPID"
	}
	stopk() {
		kill -CONT "$1" 2>/dev/null
		kill -TERM "$1" 2>/dev/null
		wait "$1" 2>/dev/null
	}
	keyf() {
		nx 0 node "$N3" --field key
		say "$OUT"
	}
	newtoken() {
		local t
		t=$("$BIN" token add --file "$TOK" --node "$N3" | tail -1)
		[ -n "$t" ] || fail "token add --node $N3 printed no token"
		say "$t"
	}
	# only111 DIR: after its first S0111, every refusal in DIR/log is S0111.
	only111() { awk '/^refused S0111 /{ s = 1 } s && /^refused / && !/^refused S0111 / { bad = 1 } END { exit bad }' "$1/log"; }

	say "3.1 a stolen token without the key"
	T1=$(newtoken)
	F1=$WORK/nl1
	fakek "$F1" "$T1"
	P1=$FPID
	waitlog 10 "$F1" 1 welcomed
	K1=$(keyf)
	[ -n "$K1" ] || fail "$N3 has no recorded key"
	kill -STOP "$P1"
	F2=$WORK/nl2
	fakek "$F2" "$T1"
	P2=$FPID
	waitlog 10 "$F2" 1 "refused S0101"
	[ "$(keyf)" = "$K1" ] || fail "the node's key changed while the stolen token waited: $(keyf), was $K1"
	waitlog $((EXP * 2 + 5)) "$F2" 1 "refused S0111"
	t0=$(date +%s)
	while [ $(($(date +%s) - t0)) -lt $((EXP * 3)) ]; do
		[ "$(keyf)" = "$K1" ] || fail "the node's key changed under the stolen token: $(keyf), was $K1"
		sleep 0.5
	done
	[ "$(logcount "$F2" welcomed)" = 0 ] || fail "the fake with the stolen token was welcomed: $(tail -3 "$F2/log")"
	only111 "$F2" || fail "after its first S0111, the fake was refused otherwise: $(grep '^refused' "$F2/log" | cut -c1-100 | tr '\n' ';')"
	n111=$(logcount "$F2" "refused S0111")
	[ "$n111" -ge 2 ] || fail "$n111 S0111 refusals in $((EXP * 3)) s, want every try refused, and more than one try"
	grep '^refused S0111 ' "$F2/log" | head -1 | grep -qF -- "nextgen token add --file $TOK --node $N3" || fail "S0111 does not name the command: $(grep '^refused S0111' "$F2/log" | head -1)"
	say "  $(logcount "$F2" "refused S0101") S0101 until the session expired, then $n111 S0111 in $((EXP * 3)) s, never welcomed; the key stayed $K1"
	say "  $(grep '^refused S0111 ' "$F2/log" | head -1 | sed "s|$TOK|TOKENS|")"

	say "3.2 a legitimate replacement: a token added after the key was last seen"
	T2=$(newtoken)
	stopk "$P2"
	fakek "$F2" "$T2"
	P2=$FPID
	waitlog 10 "$F2" 1 welcomed
	K2=$(keyf)
	[ -n "$K2" ] && [ "$K2" != "$K1" ] || fail "the key after the replacement is $K2, was $K1"
	kill -CONT "$P1"
	i=0
	while kill -0 "$P1" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 200 ] && fail "the first fake did not exit within 20 s of resuming: $(tail -3 "$F1/log")"
		sleep 0.1
	done
	wait "$P1"
	code=$?
	[ "$code" = 3 ] || fail "the first fake exited $code, want 3: $(tail -3 "$F1/log")"
	grep -q '^refused S0102 ' "$F1/log" || fail "the first fake was not refused S0102: $(tail -3 "$F1/log")"
	say "  with T2 the second fake was welcomed, and the key is now $K2; the first fake, resumed, was refused S0102 and exited 3"

	say "3.3 after a restart: a token added before it is refused for a new key"
	T3=$(newtoken)
	stopk "$P2"
	stop "$KPID"
	serve "$D" --listen-tls 127.0.0.1:0 --time-scale 10
	KPID=$SPID
	KADDR=$(cat "$D/nextgen.tls-addr")
	[ "$(pinline "$D")" = "$KPIN" ] || fail "the pin changed at the restart"
	F3=$WORK/nl3
	fakek "$F3" "$T3"
	P3=$FPID
	waitlog $((GRACE + EXP + 10)) "$F3" 1 "refused S0111"
	[ "$(logcount "$F3" welcomed)" = 0 ] || fail "the third fake was welcomed with T3"
	[ "$(keyf)" = "$K2" ] || fail "the key changed to $(keyf) with T3"
	stopk "$P3"
	T4=$(newtoken)
	fakek "$F3" "$T4"
	P3=$FPID
	waitlog 10 "$F3" 1 welcomed
	K3=$(keyf)
	[ -n "$K3" ] && [ "$K3" != "$K2" ] || fail "the key after T4 is $K3, was $K2"
	say "  T3, added before the restart: $(logcount "$F3" "refused S0101") S0101 while the restarted control plane waited, then S0111; T4, added after: welcomed with key $K3"
	stopk "$P3"
	stop "$KPID"

	say "3.4 stage2.sh step 5, with this binary"
	command -v perl >/dev/null 2>&1 || fail "stage2.sh needs perl, and this machine has none"
	mkdir -p "$WORK/stage2"
	STEPS=5 NEXTGEN=$BIN TMPDIR=$WORK/stage2 bash "$RD/scripts/stage2.sh" >"$WORK/stage2.out" 2>&1 || fail "stage2.sh 5: $(tail -5 "$WORK/stage2.out")"
	grep -E '^(== |C2 |after the restart|PASS)' "$WORK/stage2.out" | sed 's/^/  /'
fi

PASSED=1
say ""
say "PASS node-link steps $STEPS"
