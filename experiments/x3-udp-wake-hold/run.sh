#!/usr/bin/env bash
# x3: can the node hold a client's first UDP datagram while a stopped game server wakes in a
# gVisor sandbox, and deliver it so the client connects without trying again by hand?
#
# Two shapes of hold, cheapest first, and a baseline:
#   fwd   (a) a forwarder on the node owns the public port. On the first datagram from a new
#         client it starts the workload, holds that client's datagrams (32 and 64 KiB at most) and
#         sends them on when the port is bound. It relays every datagram after that, and the
#         workload sees the node's address and a port of the forwarder's.
#   nfq   (b) the kernel holds the datagram. The public port is translated to the workload's
#         address (DNAT); a rule on the forward path sends datagrams for a sleeping workload to an
#         NFQUEUE; a helper starts the wake and accepts them when the port is bound. Nothing is
#         relayed: the workload sees the client's address; connection tracking answers from the
#         public port.
#   drop  the same rule, but the helper drops while the workload wakes, as a hook that cannot
#         hold would; the client's own resend then connects.
# Both holders know the port is bound by a zero-length datagram from the node: an ICMP port
# unreachable means not yet; a reply, or silence twice while runsc state says the sandbox runs
# (alive.sh), means bound (x3udp/main.go, waitReady).
#
# Ways to wake, each timed by the client from its first datagram to its first reply:
#   cold       runsc run of the server, which loads (sleeps, touches memory) before it binds
#   restore    runsc restore of a checkpoint taken when the server was ready (image in page cache)
#   restoredc  the same with the page cache dropped first
#   resume     runsc resume of a paused sandbox
# Servers: echo binds at once; slow sleeps 5 s and touches 256 MiB before it binds.
#
# Everything is on one machine, in network namespaces whose names start x3:
#   x3cli   the clients, 172.31.0.2 and 172.31.0.3
#   x3node  stands in for the node: 172.31.0.1 is the public address; nft table x3
#   x3w1    the workload's namespace, made as the first build's agent makes one: a veth, a /32
#           (10.78.0.2), next hop 10.78.0.1. IPv4 only here.
#
# Run on the laptop. The machine is MICROVM_SSH from experiments/local.env (X3_ENV names another
# file). setup builds x3udp (the folder beside this script) for linux/amd64 and copies it there;
# the script copies itself and runs as root with sudo.
#
#   run.sh setup    build and copy x3udp; namespaces, the image bind, nft table x3
#   run.sh facts    what the node sees of a waking sandbox's port; restore's form; a paused sandbox
#   run.sh sizes    datagrams of 64 to 65507 bytes into the sandbox, three paths, awake
#   run.sh wake     the matrix: path x way x server, X3_REPS times (default 3)
#   run.sh extras   two clients in one wake; 50 datagrams while waiting; wakes that fail
#   run.sh clean    remove everything setup made
#   run.sh all      setup facts sizes wake extras clean
#
# X3_INTERVAL is the clients' resend interval (default 1s), X3_GIVEUP when a client stops (60s),
# X3_SIZE its datagram size (64). X3_SERVERS, X3_WAYS and X3_PATHS narrow the matrix
# (space-separated), and X3_EXTRAS the extras (two fifty fail-cmd fail-exit). X3_SLOW is the
# slow server's flags ("-delay 5s -mem 256"; add -touch to read its memory before each reply).
# A client with RakNet's defaults: X3_INTERVAL=500ms X3_GIVEUP=6500ms X3_SIZE=1464 (README.md,
# "The budget").
# Results: lines starting RESULT, also in results.txt on the machine.
set -uo pipefail

if [ "${1:-}" != remote ]; then
	here=$(cd "$(dirname "$0")" && pwd)
	if [ -z "${MICROVM_SSH:-}" ]; then
		# shellcheck disable=SC1090
		. "${X3_ENV:-$here/../local.env}"
	fi
	H=${MICROVM_SSH:?MICROVM_SSH is not set: see experiments/local.env}
	cmd=${1:-}
	case $cmd in
	all)
		for c in setup facts sizes wake extras clean; do "$0" $c || { "$0" clean; exit 1; }; done
		exit 0 ;;
	setup|facts|sizes|wake|extras|clean) ;;
	*) echo "usage: run.sh setup | facts | sizes | wake | extras | clean | all" >&2; exit 2 ;;
	esac
	if [ "$cmd" = setup ]; then
		d=$(mktemp -d)
		(cd "$here/x3udp" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 nice -n 19 go build -p 2 -trimpath -o "$d/x3udp" .) || exit 1
		ssh -o BatchMode=yes "$H" 'sudo mkdir -p /var/tmp/x3/bin && sudo tee /var/tmp/x3/bin/x3udp >/dev/null && sudo chmod 755 /var/tmp/x3/bin/x3udp' <"$d/x3udp" || exit 1
		rm -rf "$d"
	fi
	ssh -o BatchMode=yes "$H" 'sudo mkdir -p /var/tmp/x3 && sudo tee /var/tmp/x3/run.sh >/dev/null' <"$0" || exit 1
	# shellcheck disable=SC2029
	ssh -o BatchMode=yes "$H" "sudo X3_REPS='${X3_REPS:-}' X3_INTERVAL='${X3_INTERVAL:-}' X3_SERVERS='${X3_SERVERS:-}' X3_WAYS='${X3_WAYS:-}' X3_PATHS='${X3_PATHS:-}' X3_GIVEUP='${X3_GIVEUP:-}' X3_SIZE='${X3_SIZE:-}' X3_SLOW='${X3_SLOW:-}' X3_EXTRAS='${X3_EXTRAS:-}' bash /var/tmp/x3/run.sh remote $*" </dev/null
	exit
fi

# ---- on the machine, as root ----
shift
W=/var/tmp/x3          # work folder: the binary, the bundle, images, logs, results
R=/run/x3              # tmpfs: runsc's state, pids
RR=$R/runsc
ROOTFS=$W/rootfs       # a read-only bind of the machine's root filesystem: the sandbox's image
L=$W/log
IMG=$W/img
BIN=$W/bin/x3udp
OUT=$W/results.txt
ID=x3s1
# The agent's runsc flags are its own --root and --overlay2=root:self,size=...; the rest is
# runsc's default: systrap, --network=sandbox in a namespace of the sandbox's own. The overlay is
# in memory here because the image is a bind of / (as in x2).
RUNSC="runsc --root $RR --overlay2=root:memory"
PUB=172.31.0.1 CLI2=172.31.0.3 GW=10.78.0.1 WL=10.78.0.2 PORT=19132 KPORT=19133
INTERVAL=${X3_INTERVAL:-1s}
[ -n "$INTERVAL" ] || INTERVAL=1s
REPS=${X3_REPS:-3}
[ -n "$REPS" ] || REPS=3
GIVEUP=${X3_GIVEUP:-60s}
[ -n "$GIVEUP" ] || GIVEUP=60s
SIZE=${X3_SIZE:-64}
[ -n "$SIZE" ] || SIZE=64
SLOW=${X3_SLOW:-"-delay 5s -mem 256"}
[ -n "$SLOW" ] || SLOW="-delay 5s -mem 256"

say() { printf '%s\n' "$*"; }
die() { say "FAIL: $*" >&2; exit 1; }
res() { printf 'RESULT %s\n' "$*" | tee -a "$OUT"; }
nn() { ip netns exec x3node "$@"; }
ncli() { ip netns exec x3cli "$@"; }
mkdir -p "$W" "$L" "$R" "$RR"

# ---- the namespaces

# wl_net: the workload's namespace, made again from nothing, as the agent makes one for each
# execution (internal/agent/netns, Setup), with the host side in x3node.
wl_net() {
	ip -n x3node link del x3h1 2>/dev/null
	ip netns del x3w1 2>/dev/null
	ip netns add x3w1 &&
	ip link add x3h1 netns x3node type veth peer name eth0 netns x3w1 &&
	ip -n x3node link set x3h1 up &&
	ip -n x3w1 link set lo up &&
	ip -n x3w1 link set eth0 up &&
	ip -n x3w1 addr add $WL/32 dev eth0 &&
	ip -n x3w1 route add $GW dev eth0 scope link &&
	ip -n x3w1 route add default via $GW dev eth0 &&
	ip -n x3node addr add $GW/32 dev x3h1 &&
	ip -n x3node route replace $WL/32 dev x3h1 src $GW
}

setup() {
	say "kernel $(uname -r); $(runsc --version | head -1); $(nft --version)"
	clean_quiet
	mkdir -p "$W" "$L" "$R" "$RR" "$IMG" "$ROOTFS"
	[ -x "$BIN" ] || die "no $BIN: run setup from the laptop"
	if ! findmnt -n "$ROOTFS" >/dev/null; then
		mount --bind / "$ROOTFS" && mount -o remount,bind,ro "$ROOTFS" || die "bind / at $ROOTFS"
	fi
	ip netns add x3node && ip netns add x3cli || die "namespaces"
	ip link add x3n0 netns x3node type veth peer name x3c0 netns x3cli || die veth
	ip -n x3node addr add $PUB/24 dev x3n0
	ip -n x3cli addr add 172.31.0.2/24 dev x3c0
	ip -n x3cli addr add $CLI2/24 dev x3c0
	for n in x3node x3cli; do ip -n $n link set lo up; done
	ip -n x3node link set x3n0 up
	ip -n x3cli link set x3c0 up
	nn sysctl -qw net.ipv4.ip_forward=1
	wl_net || die "workload namespace"
	nn nft -f - <<EOF || die "nft table x3"
table ip x3 {
	set sleeping { type ipv4_addr; }
	chain publish {
		type nat hook prerouting priority dstnat; policy accept;
		iifname "x3n0" ip daddr $PUB udp dport $KPORT dnat to $WL:$PORT
	}
	chain hold {
		type filter hook forward priority filter; policy accept;
		ip daddr @sleeping udp dport $PORT counter queue num 0
	}
}
EOF
	# the wake commands. Each sends its output to a file: runsc run --detach leaves the sandbox
	# holding the command's stdout, and a pipe would keep the holder waiting for it to close. The
	# holder runs under ip netns exec, which mounts a sysfs of its own without the cgroup tree that
	# runsc needs, so each command goes back to the machine's mount namespace first (nsenter).
	cat >"$W/wake-cold.sh" <<EOF
#!/bin/sh
exec nsenter -t 1 -m -- $RUNSC run --detach --bundle $W/b $ID >>$L/srv.log 2>&1 </dev/null
EOF
	cat >"$W/wake-restore.sh" <<EOF
#!/bin/sh
exec nsenter -t 1 -m -- $RUNSC restore --detach --image-path $IMG --bundle $W/b $ID >>$L/srv.log 2>&1 </dev/null
EOF
	cp "$W/wake-restore.sh" "$W/wake-restoredc.sh"
	cat >"$W/wake-resume.sh" <<EOF
#!/bin/sh
exec nsenter -t 1 -m -- runsc --root $RR resume $ID >>$L/srv.log 2>&1 </dev/null
EOF
	cat >"$W/wake-missing.sh" <<EOF
#!/bin/sh
exec nsenter -t 1 -m -- $RUNSC restore --detach --image-path $W/no-such-image --bundle $W/b $ID >>$L/srv.log 2>&1 </dev/null
EOF
	# alive: does the workload still run? A silent probe counts as bound only if it does.
	cat >"$W/alive.sh" <<EOF
#!/bin/sh
nsenter -t 1 -m -- runsc --root $RR state $ID 2>/dev/null | jq -e '.status == "running"' >/dev/null
EOF
	chmod 755 "$W"/wake-*.sh "$W/alive.sh"
	modprobe nfnetlink_queue
	say "setup done: namespaces [$(ip netns list | awk '/^x3/ {print $1}' | tr '\n' ' ')]"
}

# ---- the sandbox

sb_stop() {
	runsc --root "$RR" kill $ID KILL >/dev/null 2>&1
	runsc --root "$RR" delete --force $ID >/dev/null 2>&1
	true
}
# bundle ARGS...: the server's bundle, made as the agent makes one: runsc spec, the namespace's path
bundle() {
	local b=$W/b
	rm -rf "$b" && mkdir -p "$b" || return 1
	(cd "$b" && runsc spec -- "$BIN" server "$@") || return 1
	jq --arg root "$ROOTFS" --arg ns /run/netns/x3w1 '
		.process.terminal = false | .hostname = "x3s1"
		| .root = {path: $root, readonly: false}
		| .linux.namespaces = ([.linux.namespaces[] | select(.type != "network")] + [{type: "network", path: $ns}])' \
		"$b/config.json" >"$b/c.json" && mv "$b/c.json" "$b/config.json"
}
sb_run() { $RUNSC run --detach --bundle "$W/b" $ID >>"$L/srv.log" 2>&1 </dev/null; }
# wait_bound: until the server answers a probe from the node (preparation, not timed)
wait_bound() { nn "$BIN" probe -target $WL:$PORT -n 300 -wait 100ms -every 50ms -until answered >/dev/null; }
asleep() { nn nft add element ip x3 sleeping "{ $WL }"; }
awake() { nn nft delete element ip x3 sleeping "{ $WL }" 2>/dev/null; true; }
shmem() { awk '/^Shmem:/ {print $2}' /proc/meminfo; }

# prep WAY SERVERARGS...: the workload stopped in the given way, its namespace fresh, marked asleep
prep() {
	local way=$1
	shift
	sb_stop
	wl_net || return 1
	bundle "$@" || return 1
	case $way in
	cold) ;;
	restore|restoredc)
		sb_run && wait_bound || return 1
		rm -rf "$IMG" && mkdir -p "$IMG"
		runsc --root "$RR" checkpoint --image-path "$IMG" $ID >>"$L/srv.log" 2>&1 || return 1
		sb_stop
		wl_net || return 1
		if [ "$way" = restoredc ]; then sync; echo 3 >/proc/sys/vm/drop_caches; fi ;;
	resume)
		sb_run && wait_bound || return 1
		local s0
		s0=$(shmem)
		runsc --root "$RR" pause $ID || return 1
		PAUSED="shmem_kib_running=$s0 paused=$(shmem)" ;;
	*) return 1 ;;
	esac
	asleep
}

# holder PATH WAKECMD LOG [FLAGS...]: start the forwarder or the queue helper in x3node
holder() {
	local path=$1 wake=$2 log=$3
	shift 3
	case $path in
	# ip netns exec, not nn: a function run in the background is a subshell, and $! would be its pid
	fwd) ip netns exec x3node "$BIN" fwd -listen $PUB:$PORT -target $WL:$PORT -wake "$wake" -alive "$W/alive.sh" "$@" >/dev/null 2>"$log" & ;;
	nfq) ip netns exec x3node "$BIN" nfq -target $WL:$PORT -wake "$wake" -alive "$W/alive.sh" -awake "nft delete element ip x3 sleeping { $WL }" "$@" >/dev/null 2>"$log" & ;;
	drop) ip netns exec x3node "$BIN" nfq -mode drop -target $WL:$PORT -wake "$wake" -alive "$W/alive.sh" -awake "nft delete element ip x3 sleeping { $WL }" "$@" >/dev/null 2>"$log" & ;;
	esac
	echo $! >"$R/holder.pid"
	for _ in $(seq 50); do grep -q listening "$log" 2>/dev/null && return 0; sleep 0.05; done
	say "holder $path did not start: $(cat "$log")"
	return 1
}
holder_stop() {
	[ -s "$R/holder.pid" ] && kill -TERM "$(cat "$R/holder.pid")" 2>/dev/null
	sleep 0.3
	rm -f "$R/holder.pid"
}
target_of() { case $1 in fwd) echo $PUB:$PORT ;; *) echo $PUB:$KPORT ;; esac; }

# summary LOG CLIENTJSON: the holder's record and the client's, on one line
summary() {
	local log=$1 c=$2
	jq -rs '
		(map(select(.ev == "wake-cmd-done")) | first) as $w | (map(select(.ev == "ready")) | first) as $r
		| "wake_cmd_ms=\($w.ms // "-") ready_ms=\($r.ms // "-") probes=\($r.probes // "-") refused=\($r.refused // "-") wakes=\(map(select(.ev == "wake-start")) | length) failed=\(map(select(.ev == "wake-failed")) | length)"' "$log"
	printf '%s\n' "$c" | jq -r '"first_reply_ms=\(.first_reply_ms) len_ok=\(.len_ok) sends=\(.sends) sends_before_reply=\(.sends_before_reply) replies=\(.replies) reply_src_ok=\(.reply_src_ok) server_saw=\(.server_saw) gave_up=\(.gave_up)"'
}

trial() { # trial PATH WAY SERVER REP
	local path=$1 way=$2 srv=$3 rep=$4 log c sargs=() PAUSED=""
	# shellcheck disable=SC2206
	[ "$srv" = slow ] && sargs=($SLOW)
	if ! prep "$way" "${sargs[@]}"; then
		res "path=$path way=$way server=$srv rep=$rep prep=failed"
		sb_stop
		return
	fi
	log=$L/$path-$way-$srv-$rep.jsonl
	holder "$path" "$W/wake-$way.sh" "$log" || return
	c=$(ncli "$BIN" client -id "$path-$way-$srv-$rep" -to "$(target_of "$path")" -interval "$INTERVAL" -giveup "$GIVEUP" -size "$SIZE")
	holder_stop
	res "path=$path way=$way server=$srv rep=$rep interval=$INTERVAL giveup=$GIVEUP size=$SIZE slow=${SLOW// /_} $(summary "$log" "$c" | tr '\n' ' ')$PAUSED"
	awake
	sb_stop
}

# ---- facts: what the node sees while a sandbox's port comes up, and what runsc needs
facts() {
	local log=$L/facts-probe.txt
	say "== before any sandbox: a probe of $WL:$PORT from the node"
	res "fact=no-sandbox probe=$(nn "$BIN" probe -target $WL:$PORT -wait 200ms | cut -d' ' -f2)"
	say "== a server that sleeps 3 s before it binds: probes every 20 ms from the moment runsc run starts"
	sb_stop; wl_net; bundle -delay 3s
	nn "$BIN" probe -target $WL:$PORT -n 400 -wait 20ms -every 20ms -until answered >"$log" &
	local pp=$!
	local t0; t0=$(date +%s.%N)
	sb_run
	local t1; t1=$(date +%s.%N)
	res "fact=runsc-run-detach-ms $(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.0f", (b-a)*1000}')"
	res "fact=eth0-addresses-while-running $(ip -n x3w1 -4 -o addr show dev eth0 | awk '{print $4}' | tr '\n' ' ')[end]"
	wait $pp
	# runs of one outcome: first and last time
	res "fact=probe-timeline $(awk '{if ($2 != p) {if (p != "") printf "%s %s-%s ms (%d); ", p, f, l, n; p = $2; f = $1; n = 0} l = $1; n++} END {printf "%s %s-%s ms (%d)", p, f, l, n}' "$log")"
	say "== restore: does runsc restore need a create first?"
	rm -rf "$IMG" && mkdir -p "$IMG"
	runsc --root "$RR" checkpoint --image-path "$IMG" $ID >>"$L/srv.log" 2>&1 && res "fact=checkpoint ok image=$(du -sm "$IMG" | cut -f1)MiB state=$(runsc --root "$RR" state $ID 2>/dev/null | jq -r .status)"
	sb_stop
	if "$W/wake-restore.sh"; then
		res "fact=restore-without-create ok"
	else
		res "fact=restore-without-create failed: $(tail -2 "$L/srv.log" | tr '\n' ' ')"
	fi
	res "fact=after-restore probe=$(nn "$BIN" probe -target $WL:$PORT -n 20 -wait 100ms -every 50ms -until answered | tail -1)"
	res "fact=restore-in-same-namespace eth0=$(ip -n x3w1 -4 -o addr show dev eth0 | awk '{print $4}' | tr '\n' ' ')[end]"
	sb_stop
	say "== restore into a namespace made again"
	wl_net
	"$W/wake-restore.sh" && res "fact=restore-fresh-namespace probe=$(nn "$BIN" probe -target $WL:$PORT -n 20 -wait 100ms -every 50ms -until answered | tail -1)"
	sb_stop
	say "== a paused sandbox: is a datagram sent while paused answered after resume?"
	wl_net; bundle
	sb_run && wait_bound
	local s0 s1; s0=$(shmem)
	res "fact=usage-running $(runsc --root "$RR" usage $ID 2>/dev/null | tr -d ' \n')"
	runsc --root "$RR" pause $ID
	s1=$(shmem)
	res "fact=paused state=$(runsc --root "$RR" state $ID | jq -r .status) usage=$(runsc --root "$RR" usage $ID 2>/dev/null | tr -d ' \n') shmem_kib_before=$s0 after=$s1"
	nn "$BIN" client -id paused -to $WL:$PORT -count 1 -interval 10ms -linger 4s >"$L/facts-paused.json" &
	local cp=$!
	sleep 1.5
	runsc --root "$RR" resume $ID
	wait $cp
	res "fact=sent-while-paused, resumed at 1.5 s: $(jq -c '{first_reply_ms, replies, server_saw}' "$L/facts-paused.json")"
	sb_stop
}

# ---- sizes: inbound UDP into the sandbox at a few sizes, awake, three paths
sizes() {
	sb_stop; wl_net; bundle
	sb_run && wait_bound || die "server did not start"
	awake
	holder fwd true "$L/sizes-fwd.jsonl" || die "forwarder"
	local s to name c
	for name in direct dnat fwd; do
		case $name in direct) to=$WL:$PORT ;; dnat) to=$PUB:$KPORT ;; fwd) to=$PUB:$PORT ;; esac
		for s in 64 1472 1473 4000 8972 20000 65507; do
			if [ $name = direct ]; then
				c=$(nn "$BIN" client -id s -to "$to" -size $s -interval 500ms -giveup 3s)
			else
				c=$(ncli "$BIN" client -id s -to "$to" -size $s -interval 500ms -giveup 3s)
			fi
			res "sizes path=$name size=$s $(printf '%s' "$c" | jq -r '"len_ok=\(.len_ok) replies=\(.replies) first_reply_ms=\(.first_reply_ms) reply_src_ok=\(.reply_src_ok)"')"
		done
		[ $name = direct ] && continue
		for s in 4000 65000; do
			c=$(ncli "$BIN" client -id s -to "$to" -size 64 -big $s -interval 500ms -giveup 3s)
			res "sizes path=$name reply_size=$s $(printf '%s' "$c" | jq -r '"reply_bytes=\(.reply_bytes) replies=\(.replies)"')"
		done
	done
	holder_stop
	sb_stop
}

wake() {
	local rep path way srv
	for rep in $(seq "$REPS"); do
		for srv in ${X3_SERVERS:-echo slow}; do
			for way in ${X3_WAYS:-cold restore restoredc resume}; do
				for path in ${X3_PATHS:-fwd nfq drop}; do
					trial $path $way $srv "$rep"
				done
			done
		done
	done
}

want() { case " ${X3_EXTRAS:-two fifty fail-cmd fail-exit} " in *" $1 "*) return 0 ;; esac; return 1; }

extras() {
	local path c1 log
	for path in fwd nfq; do
		if want two; then
			say "== $path: two clients in one cold wake of the slow server"
			prep cold -delay 5s -mem 256 || die prep
			log=$L/two-$path.jsonl
			holder $path "$W/wake-cold.sh" "$log" || return
			ncli "$BIN" client -id A -to "$(target_of $path)" -interval "$INTERVAL" -giveup 60s >"$L/two-$path-A.json" &
			local a=$!
			sleep 0.5
			ncli "$BIN" client -id B -bind $CLI2:0 -to "$(target_of $path)" -interval "$INTERVAL" -giveup 60s >"$L/two-$path-B.json"
			wait $a
			holder_stop
			res "two path=$path $(summary "$log" "$(cat "$L/two-$path-A.json")" | tr '\n' ' ')"
			res "two path=$path B $(summary "$log" "$(cat "$L/two-$path-B.json")" | tail -1)"
			res "two path=$path flows $(jq -c 'select(.ev == "flow") | {client, in, held_max, dropped, delivered}' "$log" | tr '\n' ' ')"
			awake; sb_stop
		fi
		if want fifty; then
			say "== $path: one client sends 50 datagrams, 100 ms apart, while the slow server wakes"
			prep cold -delay 5s -mem 256 || die prep
			log=$L/fifty-$path.jsonl
			holder $path "$W/wake-cold.sh" "$log" || return
			c1=$(ncli "$BIN" client -id F -to "$(target_of $path)" -count 50 -interval 100ms -linger 3s)
			holder_stop
			res "fifty path=$path $(summary "$log" "$c1" | tr '\n' ' ')seqs_answered=$(printf '%s' "$c1" | jq .seqs_answered) first_seq_replied=$(printf '%s' "$c1" | jq -r .first_seq_replied)"
			res "fifty path=$path flows $(jq -c 'select(.ev == "flow") | {client, in, held_max, dropped, delivered}' "$log" | tr '\n' ' ')"
			awake; sb_stop
		fi
		if want fail-cmd; then
			say "== $path: the wake command fails (restore from a missing image)"
			prep cold || die prep
			log=$L/fail-cmd-$path.jsonl
			holder $path "$W/wake-missing.sh" "$log" || return
			c1=$(ncli "$BIN" client -id X -to "$(target_of $path)" -interval "$INTERVAL" -giveup 8s)
			holder_stop
			res "fail-cmd path=$path $(summary "$log" "$c1" | tr '\n' ' ')"
			res "fail-cmd path=$path flows $(jq -c 'select(.ev == "flow" or .ev == "discard") | del(.t)' "$log" | tr '\n' ' ')"
			awake; sb_stop
		fi
		if want fail-exit; then
			say "== $path: the server exits at start: the sandbox stops, and the hold must not take the silence for a bound port"
			prep cold -exit 1 || die prep
			log=$L/fail-exit-$path.jsonl
			holder $path "$W/wake-cold.sh" "$log" -ready-timeout 3s || return
			c1=$(ncli "$BIN" client -id Y -to "$(target_of $path)" -interval "$INTERVAL" -giveup 10s)
			holder_stop
			res "fail-exit path=$path $(summary "$log" "$c1" | tr '\n' ' ')"
			res "fail-exit path=$path flows $(jq -c 'select(.ev == "flow" or .ev == "discard") | del(.t)' "$log" | tr '\n' ' ')"
			awake; sb_stop
		fi
	done
}

clean_quiet() {
	[ -s "$R/holder.pid" ] && kill -TERM "$(cat "$R/holder.pid")" 2>/dev/null
	pkill -f "$BIN" 2>/dev/null
	for s in $(runsc --root "$RR" list -quiet 2>/dev/null); do
		runsc --root "$RR" kill "$s" KILL >/dev/null 2>&1
		runsc --root "$RR" delete --force "$s" >/dev/null 2>&1
	done
	sleep 0.3
	for n in $(ip netns list | awk '/^x3/ {print $1}'); do ip netns del "$n"; done
	findmnt -n "$ROOTFS" >/dev/null && umount -R "$ROOTFS"
	findmnt -rn -o TARGET | grep "^$R/" | xargs -r -n1 umount
	true
}

clean() {
	clean_quiet
	rm -rf "$R" "$W"
	# the modules this run loaded (nf_tables and nfnetlink were loaded before it); best effort
	modprobe -r nft_queue nfnetlink_queue nft_nat nft_chain_nat nf_nat nf_conntrack nf_defrag_ipv6 nf_defrag_ipv4 veth 2>/dev/null
	say "left: namespaces [$(ip netns list | awk '/^x3/' | tr '\n' ' ')] mounts [$(findmnt -rn -o TARGET | grep -c x3)] runsc [$(pgrep -fc 'runsc.*x3' || true)] x3udp [$(pgrep -fc x3udp || true)] files [$(ls -d "$W" "$R" 2>/dev/null)] nfnetlink_queue [$(lsmod | grep -c '^nfnetlink_queue' || true)]"
}

case ${1:-} in
setup) setup ;;
facts) facts ;;
sizes) sizes ;;
wake) wake ;;
extras) extras ;;
clean) clean ;;
*) die "unknown command ${1:-}" ;;
esac
