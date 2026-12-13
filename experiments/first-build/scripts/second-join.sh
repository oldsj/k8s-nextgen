#!/usr/bin/env bash
# shellcheck disable=SC2016 # commands quoted to run on a machine
# second-join.sh: slice J of plans/second-node.md, "One file, one command" (its "Build log: J").
# One credential file, made on the cluster's machine, joins a second machine as a node with one
# command, within an hour, once.
#
#   scripts/second-join.sh             the laptop steps, then J.1 to J.7 on two machines
#   scripts/second-join.sh laptop      the laptop steps only
#   scripts/second-join.sh machines    J.1 to J.7 only
#
# The laptop steps run a control plane on 127.0.0.1 (TLS on a free port, time scale 10) with
# fake nodes, and show the two rules of the control plane's that need no machine:
#   J.5f  a node's credential file with an enrol-by time (token add --node --expires D --out):
#         a node enrolled by then reconnects after it, and the file brings no other key after
#         it (S0111); a first enrolment after it is refused before any session, A0100, with the
#         command that makes a new file
#   J.4f  the same file with another key, within its time, is refused S0101 while the node is
#         live, then S0111, naming the bundle's command, and the node's key does not change; on
#         those lines install --join's function taken names the lost race in one line, and on
#         the welcomed node's lines it says nothing
#
# The machine steps need SECOND_A_SSH and SECOND_B_SSH, two machines as ssh hosts, and
# SECOND_SSH_CONFIG, if set, the ssh configuration file to read for them; each may come from the
# environment or from experiments/local.env, and none is printed, nor any address or host name
# (each is masked in what is printed). Each machine is a fresh Ubuntu 24.04 (amd64) with
# passwordless sudo and the network to fetch packages and one image. Without them, J.1 to J.7
# print SKIP and the script exits 0 after the laptop steps. On A the script builds the bundle
# (scripts/first/bundle.sh), installs a cluster with sudo ./nextgen/install, and runs a page as
# getting-started does (a workload, no route); then:
#   J.1  the control plane's TLS port is on loopback only, and B cannot reach it; install node
#        moves it to A's address with one restart of the server: node-1 reconnects, the page's
#        instance and its sandbox keep running, and B reaches the port
#   J.2  sudo ./nextgen/install node node-2 writes node-2.cred, mode 0600, the user's who ran
#        sudo, with the server, the pin, the node, the architecture, an enrol-by time an hour
#        ahead and the token; the token is in none of what install printed
#   J.6  on the fresh B, a copy of the file naming arm64, and a file whose enrol-by time has
#        passed, each stop install --join with nothing changed (B compared before and after)
#   J.3  sudo ./nextgen/install --join node-2.cred on B: node-2 enrolled; on B the binary, the
#        agent and the drain unit, wireguard-tools for the path between nodes (release 12), and
#        no server, gateway, store, token file, owner's token or gateway user
#   J.4  a fake node on B with another key and node-2's file: S0101, then S0111 naming
#        sudo ./nextgen/install node node-2; the key A records does not change; the real agent
#        is welcomed again after
#   J.5  a file used after its enrol-by time is refused before any session (A0100, with its
#        words, from B; the server's line; no node-3 on A); a node enrolled within its time
#        reconnects after it (a fake node-4 with a 25 s file)
#   J.7  sudo ./nextgen/install remove on B leaves it as it was before J.6; on A, token remove
#        and node remove end node-2
#
# What it does not do: it never creates, starts or deletes a machine, and refuses one marked live
# (/etc/nextgen/live), installed (/etc/nextgen, /var/lib/nextgen, /usr/local/bin/nextgen), or
# not amd64. Its work folder on each machine is /var/tmp/nextgen-join, removed at the end; A is
# left with its cluster. On the laptop: a work folder under TMPDIR, removed after a pass.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-all}
case $MODE in all | laptop | machines) ;; *) echo "usage: scripts/second-join.sh [laptop|machines]" >&2; exit 1 ;; esac
say() { printf '%s\n' "$*"; }
STEP=setup PASSED=0 PIDS=""
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/second-join.XXXXXX")
MASK="s/^\$//"
mask() { sed -e "$MASK"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" | mask >&2
	say "work folder kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p
	for p in $PIDS; do kill -CONT "$p" 2>/dev/null; kill -TERM "$p" 2>/dev/null; done
	for p in $PIDS; do wait "$p" 2>/dev/null; done
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
BIN=$WORK/nextgen
tokenof() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["token"])' "$1"; }
field() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$1" "$2"; }

# ---- the laptop steps ------------------------------------------------------------------------
laptop() {
	step "laptop: a control plane on 127.0.0.1 and fake nodes"
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go build"
	local TOK=$WORK/tokens D=$WORK/cp OWNER TADDR PIN
	OWNER=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	[ -n "$OWNER" ] || fail "no owner's token"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.key" --listen-tls 127.0.0.1:0 --time-scale 10 >>"$D.out" 2>>"$D.err" &
	local SPID=$!
	PIDS="$PIDS $SPID"
	local i=0
	while [ ! -s "$D/nextgen.addr" ]; do
		kill -0 "$SPID" 2>/dev/null || fail "the server exited: $(tail -3 "$D.err")"
		i=$((i + 1)); [ $i -gt 300 ] && fail "the server did not listen within 30 s"
		sleep 0.1
	done
	TADDR=$(cat "$D/nextgen.tls-addr")
	PIN=$("$BIN" authority --dir "$D" --secret-key "$D.key") || fail "nextgen authority"
	ownerdo() { NEXTGEN_TOKEN=$OWNER "$BIN" "$@" --dir "$D" 2>&1; }
	# cred NODE D: a node's credential file with an enrol-by time D ahead, in $WORK/NODE.cred.
	cred() {
		local out
		out=$("$BIN" token add --file "$TOK" --node "$1" --expires "$2" --out "$WORK/$1.cred" --server "https://$TADDR" --authority "$PIN" 2>&1) || fail "token add --node $1 --expires $2: $out"
		case $out in *"to enrol by "*) ;; *) fail "token add --node $1 --expires $2 does not say the enrol-by time: $out" ;; esac
		python3 -I - "$WORK/$1.cred" "$out" "$1" <<'PY' || fail "the credential file $1.cred: see above"
import json, os, platform, sys
p, out, node = sys.argv[1], sys.argv[2], sys.argv[3]
m = os.stat(p).st_mode & 0o777
c = json.load(open(p))
bad = []
if m != 0o600: bad.append("mode %o" % m)
for k in ("server", "authority", "node", "arch", "enrol_by", "token"):
    if not c.get(k): bad.append("no " + k)
if c.get("node") != node: bad.append("node %r" % c.get("node"))
if c.get("token") and c["token"] in out: bad.append("token add printed the token")
if bad:
    print("  " + "; ".join(bad)); sys.exit(1)
PY
	}
	# fake NODE DIR CRED: a fake node over https:// with the pin, its pid in $FPID, its lines in DIR/log.
	fake() {
		local t
		mkdir -p "$2"
		t=$(tokenof "$3")
		NEXTGEN_TOKEN=$t "$BIN" fake run --server "https://$TADDR" --authority "$PIN" --node "$1" --dir "$2" --time-scale 10 >>"$2/log" 2>&1 &
		FPID=$!
		PIDS="$PIDS $FPID"
	}
	count() { grep -c "^$2" "$1/log" 2>/dev/null || true; }
	waitlog() { # waitlog SECS DIR N PATTERN
		local i=0
		while [ "$(count "$2" "$4")" -lt "$3" ]; do
			i=$((i + 1)); [ $i -gt $(($1 * 10)) ] && fail "waited $1 s for $3 lines \"$4\" in $2/log: $(tail -3 "$2/log")"
			sleep 0.1
		done
	}
	stopf() { kill -CONT "$1" 2>/dev/null; kill -TERM "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
	untilpast() { # untilpast CRED: sleep until its enrol-by time has passed, by a second
		local left
		left=$(python3 -I -c 'import datetime, json, sys; t = datetime.datetime.fromisoformat(json.load(open(sys.argv[1]))["enrol_by"].replace("Z", "+00:00")); print(max(0, int((t - datetime.datetime.now(datetime.timezone.utc)).total_seconds()) + 2))' "$1")
		sleep "$left"
	}

	step "J.5f a first enrolment after the enrol-by time is refused; a node enrolled by then reconnects"
	cred node-2 8s
	local F2=$WORK/f2 P2
	fake node-2 "$F2" "$WORK/node-2.cred"
	P2=$FPID
	waitlog 8 "$F2" 1 welcomed
	local K2
	K2=$(ownerdo node node-2 --field key)
	[ -n "$K2" ] || fail "node-2 has no recorded key after its welcome"
	say "  node-2 enrolled with its file, within its 8 s; key $K2"
	untilpast "$WORK/node-2.cred"
	stopf "$P2"
	fake node-2 "$F2" "$WORK/node-2.cred"
	P2=$FPID
	waitlog 10 "$F2" 2 welcomed
	[ "$(ownerdo node node-2 --field key)" = "$K2" ] || fail "node-2's key changed on its reconnect"
	say "  after its enrol-by time, node-2 (the same key) reconnected and was welcomed again"
	# Past the time, the file brings no new key either, even one the S0111 rule would let in.
	local F2x=$WORK/f2x P2x
	kill -STOP "$P2"
	fake node-2 "$F2x" "$WORK/node-2.cred"
	P2x=$FPID
	waitlog 20 "$F2x" 1 "refused S0111"
	[ "$(count "$F2x" welcomed)" = 0 ] || fail "another key with node-2's passed file was welcomed: $(tail -3 "$F2x/log")"
	[ "$(ownerdo node node-2 --field key)" = "$K2" ] || fail "node-2's key changed under another key"
	local lx
	lx=$(grep -m1 '^refused S0111 ' "$F2x/log")
	case $lx in *"with a token that was to enrol a machine by "*", which has passed"*"sudo ./nextgen/install node node-2"*) ;; *) fail "S0111 to another key with the passed file does not say the time has passed: $lx" ;; esac
	stopf "$P2x"
	stopf "$P2"
	say "  another key with node-2's file after its time: S0111, \"$(say "$lx" | grep -o 'with a token that was to enrol a machine by [^ ]*, which has passed')\"; the key stayed $K2"
	cred node-3 2s
	untilpast "$WORK/node-3.cred"
	local F3=$WORK/f3 P3
	fake node-3 "$F3" "$WORK/node-3.cred"
	P3=$FPID
	sleep 6
	[ "$(count "$F3" welcomed)" = 0 ] || fail "node-3 was welcomed after its enrol-by time: $(tail -3 "$F3/log")"
	grep -q '^node node-3: refused before its session: its token was to enrol a first machine by ' "$D.out" || fail "the server printed no refusal of node-3 before its session: $(tail -3 "$D.out")"
	[ -z "$(NEXTGEN_TOKEN=$OWNER "$BIN" node node-3 --field key --dir "$D" 2>/dev/null)" ] || fail "node-3 has a recorded key: $(ownerdo node node-3)"
	# The answer's words, as an agent is given them (the fake prints none): debug bind dials once
	# with the fake's key and prints the refused upgrade. The token goes through the environment.
	stopf "$P3"
	local ans
	ans=$(NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN=$(tokenof "$WORK/node-3.cred") "$BIN" debug bind --server "https://$TADDR" --authority "$PIN" --node node-3 --dir "$F3" 2>&1)
	case $ans in *"upgrade refused: 401 Unauthorized: "*"error[A0100] node node-3's token was to enrol a first machine by "*"sudo ./nextgen/install node node-3"*) ;; *) fail "the answer to node-3 is not A0100 with the command: $ans" ;; esac
	say "  node-3, 2 s past its enrol-by time: never welcomed; $(say "$ans" | grep -o 'error\[A0100\][^,]*'), and the command"
	say "PASS J.5f a node's file with an enrol-by time: enrolled by then, the node reconnects after it, and no other key comes in with it (S0111); a first enrolment after it is refused before any session, A0100, with sudo ./nextgen/install node NAME"

	step "J.4f the same file with another key, within its time: S0101 while the node is live, then S0111 with the bundle's command"
	cred node-4 1h
	local F4a=$WORK/f4a P4a F4=$WORK/f4 P4 K4
	fake node-4 "$F4a" "$WORK/node-4.cred"
	P4a=$FPID
	waitlog 8 "$F4a" 1 welcomed
	K4=$(ownerdo node node-4 --field key)
	[ -n "$K4" ] || fail "node-4 has no recorded key after its welcome"
	kill -STOP "$P4a"
	fake node-4 "$F4" "$WORK/node-4.cred"
	P4=$FPID
	waitlog 10 "$F4" 1 "refused S0101"
	waitlog 20 "$F4" 1 "refused S0111"
	sleep 2
	[ "$(count "$F4" welcomed)" = 0 ] || fail "the fake with another key was welcomed: $(tail -3 "$F4/log")"
	[ "$(ownerdo node node-4 --field key)" = "$K4" ] || fail "node-4's key changed under another key"
	local l
	l=$(grep -m1 '^refused S0111 ' "$F4/log")
	case $l in *"nextgen token add --file $TOK --node node-4"*"sudo ./nextgen/install node node-4"*) ;; *) fail "S0111 does not name both commands: $l" ;; esac
	# What install --join says when its agent is not welcomed: its function taken, on these lines.
	local said
	eval "$(sed -n '/^taken() {/,/^}/p' "$ROOT/scripts/first/install")"
	command -v taken >/dev/null || fail "scripts/first/install has no function taken"
	said=$(taken node-4 <"$F4/log")
	case $said in "another key holds node node-4 (S0111): another machine may have enrolled as node-4 with a copy of this file."*"sudo ./nextgen/install node node-4 makes a new file"*) ;; *) fail "install's taken on the refused fake's lines said: $said" ;; esac
	[ -z "$(taken node-4 <"$F4a/log")" ] || fail "install's taken on the welcomed node's lines said: $(taken node-4 <"$F4a/log")"
	stopf "$P4"
	stopf "$P4a"
	say "  install --join would say: $said"
	say "  $(count "$F4" "refused S0101") S0101, then $(count "$F4" "refused S0111") S0111; never welcomed; the key stayed $K4"
	say "  ...$(say "$l" | sed "s|$TOK|TOKENS|; s/.*\(A new key needs\)/\1/")"
	say "PASS J.4f node-4's file (an hour) with another key is refused S0111, with nextgen token add and sudo ./nextgen/install node node-4, and the key is unchanged; install --join's words name the lost race and the command"
	kill -TERM "$SPID" 2>/dev/null
	wait "$SPID" 2>/dev/null
}

[ "$MODE" = machines ] || laptop

# ---- the two machines ------------------------------------------------------------------------
if [ -f "$ROOT/../local.env" ]; then
	for v in SECOND_A_SSH SECOND_B_SSH SECOND_SSH_CONFIG; do
		eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
	done
fi
if [ "$MODE" = laptop ] || [ -z "${SECOND_A_SSH:-}" ] || [ -z "${SECOND_B_SSH:-}" ]; then
	[ "$MODE" = laptop ] || say "SKIP J.1 to J.7: SECOND_A_SSH and SECOND_B_SSH are not set: no machines"
	PASSED=1
	exit 0
fi
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
[ -n "${SECOND_SSH_CONFIG:-}" ] && SSHO=(-F "$SECOND_SSH_CONFIG" "${SSHO[@]}")
RD=/var/tmp/nextgen-join
# shellcheck disable=SC2029 # the commands are this script's, expanded here on purpose
sshA() { ssh "${SSHO[@]}" "$SECOND_A_SSH" "$@"; }
# shellcheck disable=SC2029
sshB() { ssh "${SSHO[@]}" "$SECOND_B_SSH" "$@"; }
onA() { sshA "sudo -n bash -s"; }
onB() { sshB "sudo -n bash -s"; }
OUT=""
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $(say "$OUT" | tail -8)"; }

step "setup: two fresh machines, the bundle, a cluster on A with a page"
for m in A B; do
	r=$("ssh$m" 'sudo -n bash -s' <<'EOF'
[ -e /etc/nextgen/live ] && { echo "marked live (/etc/nextgen/live)"; exit 0; }
for p in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen; do [ -e $p ] && { echo "has an installation ($p)"; exit 0; }; done
[ "$(uname -m)" = x86_64 ] || { echo "not amd64"; exit 0; }
a=$(ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
echo "fresh $a $(hostname)"
EOF
)
	case $r in "fresh "*) ;; *) fail "machine $m refused: ${r:-does not answer over ssh}" ;; esac
	# shellcheck disable=SC2034 # read by the eval below
	read -r _ a h <<<"$r"
	eval "ADDR_$m=\$a HOST_$m=\$h"
done
[ -n "$ADDR_A" ] && [ -n "$ADDR_B" ] || fail "a machine has no IPv4 default route"
MASK="s/$ADDR_A/A-ADDRESS/g; s/$ADDR_B/B-ADDRESS/g; s/$HOST_A/A-HOST/g; s/$HOST_B/B-HOST/g"
say "  A and B are fresh (Ubuntu, amd64, nothing installed)"
BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --out "$WORK" 2>"$WORK/bundle.err" | tail -1)
[ -f "$BUNDLE" ] || fail "scripts/first/bundle.sh: $(tail -3 "$WORK/bundle.err")"
for m in A B; do
	"ssh$m" "rm -rf $RD && mkdir -p $RD && cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" || fail "copying the bundle to $m"
done
say "  the bundle ($(basename "$BUNDLE")) is unpacked in $RD on both"
OUT=$(sshA "cd $RD && sudo -n ./nextgen/install" 2>&1) || fail "install on A: $(say "$OUT" | tail -5)"
need "made:  a one-node cluster named home"
say "  A: $(say "$OUT" | grep '^install: done' | mask)"
OUT=$(onA 2>&1 <<EOF
cd $RD && cat >page.ts <<'P'
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  user: "1000",
  command: ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
  ports: [{ port: 8080 }],
});
P
nextgen apply -f page.ts --wait
EOF
)
need "converged: workload page" "apply of the page on A"
say "  A: the page runs: $(say "$OUT" | grep -m1 'converged: workload page' | cut -c1-80)"

# The state of A that the move must keep: the page's instance, its sandbox processes, the node's session.
astate() {
	onA <<'EOF'
echo "instance $(nextgen view workload page --tenant home --field instance.id) $(nextgen view workload page --tenant home --field instance.node) $(nextgen view workload page --tenant home --field ready)"
echo "sandboxes $(pgrep -f runsc-sandbox | sort -n | tr '\n' ' ')"
echo "session $(nextgen node node-1 --field session)"
echo "server $(systemctl show -p MainPID --value nextgen-server.service)"
echo "agent $(systemctl show -p MainPID --value nextgen-agent.service)"
echo "listen $(ss -Htln 'sport = :7643' | awk '{ print $4 }' | sort | tr '\n' ' ')"
EOF
}
reachB() { sshB "timeout 5 bash -c 'exec 3<>/dev/tcp/$ADDR_A/7643' 2>/dev/null && echo open || echo closed"; }
sv() { say "$1" | sed -n "s/^$2 //p"; }

step "J.1 the TLS port moves off loopback only when a second node is asked for"
S0=$(astate)
[ "$(sv "$S0" listen)" = "127.0.0.1:7643 " ] || fail "before install node, the TLS port listens at $(sv "$S0" listen | mask), not 127.0.0.1:7643 only"
[ "$(reachB)" = closed ] || fail "before install node, B reaches A's port 7643"
case $(sv "$S0" instance) in *" node-1 ready") ;; *) fail "the page is not ready on node-1: $(sv "$S0" instance)" ;; esac
[ -n "$(sv "$S0" sandboxes)" ] || fail "no sandbox process on A"
say "  before: the TLS port at 127.0.0.1:7643 only; B cannot reach A's port 7643; the page's instance $(sv "$S0" instance)"
OUT=$(sshA "cd $RD && sudo -n ./nextgen/install node node-2" 2>&1) || fail "install node node-2: $(say "$OUT" | tail -5)"
INSTALL_NODE_OUT=$OUT
S1=$(astate)
[ "$(sv "$S1" listen)" = "$ADDR_A:7643 " ] || fail "after install node, the TLS port listens at $(sv "$S1" listen | mask)"
[ "$(sv "$S1" server)" != "$(sv "$S0" server)" ] || fail "the server was not restarted"
[ "$(sv "$S1" instance)" = "$(sv "$S0" instance)" ] || fail "the page's instance changed: $(sv "$S1" instance), was $(sv "$S0" instance)"
[ "$(sv "$S1" sandboxes)" = "$(sv "$S0" sandboxes)" ] || fail "the sandbox processes changed: $(sv "$S1" sandboxes), were $(sv "$S0" sandboxes)"
[ -n "$(sv "$S1" session)" ] && [ "$(sv "$S1" session)" != "$(sv "$S0" session)" ] || fail "node-1 has no new session: $(sv "$S1" session)"
[ "$(reachB)" = open ] || fail "after install node, B does not reach A's port 7643"
say "  after: the TLS port at A-ADDRESS:7643 only; the server restarted once (pid changed); node-1 reconnected (new session); the page's instance and its $(sv "$S1" sandboxes | wc -w | tr -d ' ') sandbox processes unchanged; B reaches the port"
say "  install said: $(say "$INSTALL_NODE_OUT" | grep '^moved:' | mask)"
say "PASS J.1 install node moves the control plane's TLS port from loopback to A's address, with one restart of the server; node-1 reconnects and no instance stops"

step "J.2 one file, mode 0600, for the person who ran sudo, and no token printed"
OUT=$(sshA "bash -s" <<EOF
cd $RD
stat -c 'mode %a owner %U' node-2.cred
echo "me \$(id -un)"
python3 -I - node-2.cred <<'PY'
import datetime, json, sys
c = json.load(open(sys.argv[1]))
t = datetime.datetime.fromisoformat(c["enrol_by"].replace("Z", "+00:00"))
left = (t - datetime.datetime.now(datetime.timezone.utc)).total_seconds()
print("fields", " ".join(k for k in ("server", "authority", "node", "arch", "enrol_by", "token") if c.get(k)))
print("server", c["server"]); print("node", c["node"]); print("arch", c["arch"]); print("left", int(left))
print("authority", c["authority"][:15])
PY
EOF
)
[ "$(sv "$OUT" mode | cut -d' ' -f1)" = 600 ] || fail "node-2.cred: $(sv "$OUT" mode)"
[ "$(sv "$OUT" mode | sed 's/.*owner //')" = "$(sv "$OUT" me)" ] || fail "node-2.cred is owned by $(sv "$OUT" mode | sed 's/.*owner //'), not the user who ran sudo"
[ "$(sv "$OUT" fields)" = "server authority node arch enrol_by token" ] || fail "node-2.cred holds only: $(sv "$OUT" fields)"
[ "$(sv "$OUT" server)" = "https://$ADDR_A:7643" ] || fail "node-2.cred's server is $(sv "$OUT" server | mask)"
[ "$(sv "$OUT" node)" = node-2 ] && [ "$(sv "$OUT" arch)" = amd64 ] || fail "node-2.cred: node $(sv "$OUT" node), arch $(sv "$OUT" arch)"
L=$(sv "$OUT" left)
[ "$L" -gt 3300 ] && [ "$L" -le 3600 ] || fail "node-2.cred's enrol-by time is $L s ahead, not about an hour"
# The token is in nothing install printed: checked on A, where the file is.
printf '%s' "$INSTALL_NODE_OUT" | sshA "cat >$RD/node.out"
OUT2=$(sshA "cd $RD && python3 -I -c 'import json, sys; t = json.load(open(\"node-2.cred\"))[\"token\"]; print(\"printed\" if t in open(\"node.out\").read() else \"not printed\")'; rm -f node.out")
[ "$OUT2" = "not printed" ] || fail "install node printed the token"
say "  node-2.cred: mode 600, owner the user who ran sudo; server https://A-ADDRESS:7643, authority $(sv "$OUT" authority)..., node node-2, arch amd64, enrol by in $((L / 60)) min, a token; the token is not in install's output"
say "  install said: $(say "$INSTALL_NODE_OUT" | grep -m1 '^opens:' | mask)"
say "PASS J.2 sudo ./nextgen/install node node-2 writes one file, mode 0600, for the person who ran sudo, with the server, the pin, the node, the architecture, an enrol-by time an hour ahead and the token, and prints no token"

# B as it is: what install --join could change.
snapB() {
	onB <<'EOF'
for p in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen /usr/local/bin/runsc /usr/local/bin/gvisor-bin /usr/local/lib/nextgen /run/nextgen; do [ -e $p ] && echo "present $p"; done
echo "units $(ls /etc/systemd/system | grep nextgen | tr '\n' ' ')"
echo "loaded $(systemctl list-units --all --no-legend --plain 'nextgen*' | awk '{ print $1 }' | tr '\n' ' ')"
echo "packages $(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' | awk '$1 == "ii" { print $2 }' | sort | sha256sum | cut -c1-16)"
echo "users $(getent passwd nextgen-gw | cut -d: -f1)"
echo "links $(ip -br link | awk '{ print $1 }' | sort | tr '\n' ' ')"
echo "nft $(nft list tables 2>/dev/null | sort | tr '\n' ' ')"
echo "forward $(cat /proc/sys/net/ipv4/ip_forward) $(cat /proc/sys/net/ipv6/conf/all/forwarding)"
EOF
}
# Files for B, mode 0600, in its work folder: node-2's, a copy naming arm64, and node-3's (2 s).
sshA "cat $RD/node-2.cred" | sshB "umask 077 && cat >$RD/node-2.cred" || fail "copying node-2.cred to B"
PIN_A=$(sshA "python3 -I -c 'import json; print(json.load(open(\"$RD/node-2.cred\"))[\"authority\"])'")
OUT=$(sshA "cd $RD && sudo -n nextgen token add --file /etc/nextgen/tokens --node node-3 --expires 2s --out $RD/node-3.cred --server https://$ADDR_A:7643 --authority $PIN_A" 2>&1) || fail "token add node-3: $(say "$OUT" | mask)"
sshA "cat $RD/node-3.cred" | sshB "umask 077 && cat >$RD/node-3.cred" || fail "copying node-3.cred to B"
sshB "cd $RD && umask 077 && python3 -I -c 'import json, sys; c = json.load(open(\"node-2.cred\")); c[\"arch\"] = \"arm64\"; json.dump(c, open(\"node-2-arm64.cred\", \"w\"))'" || fail "the arm64 copy"

step "J.6 a file for another architecture, and one past its enrol-by time, stop install --join with nothing changed"
B0=$(snapB)
OUT=$(sshB "cd $RD && sudo -n ./nextgen/install --join node-2-arm64.cred" 2>&1) && fail "install --join with the arm64 file succeeded: $(say "$OUT" | tail -3 | mask)"
need "is for a linux/arm64 cluster; this machine is linux/amd64" "install --join node-2-arm64.cred"
need "Nothing was changed"
ARMSAID=$(say "$OUT" | grep 'linux/arm64' | sed 's/^install: //' | mask)
[ "$(snapB)" = "$B0" ] || fail "B changed after the refused arm64 join: $(diff <(say "$B0") <(snapB) | mask)"
sleep 2
OUT=$(sshB "cd $RD && sudo -n ./nextgen/install --join node-3.cred" 2>&1) && fail "install --join with node-3's passed file succeeded"
need "that has passed: the control plane refuses a first enrolment with it" "install --join node-3.cred"
need "sudo ./nextgen/install node node-3"
[ "$(snapB)" = "$B0" ] || fail "B changed after the refused node-3 join: $(diff <(say "$B0") <(snapB) | mask)"
say "  arm64: $ARMSAID"
say "  node-3, past its time: $(say "$OUT" | grep 'has passed' | sed 's/^install: //' | cut -c1-150 | mask)..."
say "  B compared before and after each: the same (paths, unit files, loaded units, packages, users, links, nft tables, forwarding)"
say "PASS J.6 install --join stops before anything changes on a file for another architecture (and on one past its enrol-by time)"

step "J.3 install --join on B: only the agent and the drain unit, enrolled as node-2"
OUT=$(sshB "cd $RD && sudo -n ./nextgen/install --join node-2.cred" 2>&1) || fail "install --join on B: $(say "$OUT" | tail -6 | mask)"
need "made:  node node-2 of the cluster"
JOINSAID=$(say "$OUT" | grep '^install: done' | mask)
need "met      the control plane at $ADDR_A, TCP port 7643, answers from here"
KB=$(sshA "sudo -n nextgen node node-2 --field key")
SB=$(sshA "sudo -n nextgen node node-2 --field session")
[ -n "$KB" ] && [ -n "$SB" ] || fail "A records no key or no session for node-2 (key ${KB:-none}, session ${SB:-none})"
OUT=$(onB <<'EOF'
echo "active $(systemctl is-active nextgen-agent.service nextgen-drain.service | tr '\n' ' ')"
echo "units $(ls /etc/systemd/system | grep '^nextgen' | tr '\n' ' ')"
echo "etc $(ls /etc/nextgen | tr '\n' ' ')"
echo "varlib $(ls /var/lib/nextgen | tr '\n' ' ')"
echo "cred $(stat -c '%a %U' /etc/nextgen/node.cred)"
echo "gwuser $(getent passwd nextgen-gw | cut -d: -f1)"
echo "wg $(command -v wg)$(dpkg-query -W -f ' ${Status}' wireguard-tools 2>/dev/null)"
echo "procs $(pgrep -a nextgen | awk '{ print $2, $3 }' | sort -u | tr '\n' ' ')"
echo "listen $(ss -Htlnp | grep '"nextgen"' | awk '{ print $4 }' | sort -u | tr '\n' ' ')"
echo "resolver $(journalctl -u nextgen-agent.service -o cat | sed -n 's/^resolver: on \([^,]*\),.*/\1/p' | tail -1)"
echo "record $(tr '\n' ' ' </etc/nextgen/bundle.record | sed 's/package=[^ ]* //g')"
EOF
)
[ "$(sv "$OUT" active)" = "active active " ] || fail "on B the agent and the drain are: $(sv "$OUT" active)"
[ "$(sv "$OUT" units)" = "nextgen-agent.service nextgen-drain.service " ] || fail "on B the unit files are: $(sv "$OUT" units)"
[ "$(sv "$OUT" etc)" = "agent.env bundle.record node.cred " ] || fail "on B /etc/nextgen holds: $(sv "$OUT" etc)"
[ "$(sv "$OUT" varlib)" = "agent images " ] || fail "on B /var/lib/nextgen holds: $(sv "$OUT" varlib)"
[ "$(sv "$OUT" cred)" = "600 root" ] || fail "on B /etc/nextgen/node.cred is $(sv "$OUT" cred)"
[ -z "$(sv "$OUT" gwuser)" ] || fail "on B there is a gateway user"
# install --join installs wireguard-tools on purpose since release 12 (plans/release-12.md, slice
# N): the agent publishes its key for the path between nodes only once it finds wg.
case $(sv "$OUT" wg) in /*" install ok installed") ;; *) fail "on B wireguard-tools is not installed, which install --join installs for the path between nodes: \"$(sv "$OUT" wg)\"" ;; esac
# The agent's resolver for its instances listens at the address its log names (port 53), as
# on any node; nothing else of nextgen listens on TCP.
[ -n "$(sv "$OUT" resolver)" ] || fail "B's agent logged no resolver address"
for l in $(sv "$OUT" listen); do
	[ "$l" = "$(sv "$OUT" resolver)" ] || fail "on B nextgen listens on TCP at $(say "$l" | mask), not only at its instances' resolver ($(sv "$OUT" resolver))"
done
say "  $JOINSAID"
say "  A records node-2 with key $KB and an open session"
say "  B: active: nextgen-agent, nextgen-drain; unit files: $(sv "$OUT" units); /etc/nextgen: $(sv "$OUT" etc); /var/lib/nextgen: $(sv "$OUT" varlib)"
say "  B: no server, gateway, store, token file or owner's token; no user nextgen-gw; wg $(sv "$OUT" wg | cut -d' ' -f1), from wireguard-tools, for the path between nodes; nextgen listens on TCP only at its instances' resolver ($(sv "$OUT" listen | tr -d ' ')); processes: $(sv "$OUT" procs)"
say "  B's record: $(sv "$OUT" record)"
say "PASS J.3 sudo ./nextgen/install --join node-2.cred installs only the agent and the drain unit, with wireguard-tools for the path between nodes, and node-2 enrols with the server and the pin from the file"

step "J.4 the same file with another key: S0101, then S0111 with the command that makes a new file"
W0=$(sshB "sudo -n journalctl -u nextgen-agent.service -o cat | grep -c '^welcomed '")
# The real agent is frozen, as a live node whose session has not yet expired, then let go.
OUT=$(onB 2>&1 <<EOF
kill -STOP \$(systemctl show -p MainPID --value nextgen-agent.service)
c=/etc/nextgen/node.cred
S=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["server"])' \$c)
P=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["authority"])' \$c)
T=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["token"])' \$c)
rm -rf $RD/f4 && mkdir -p $RD/f4
NEXTGEN_TOKEN=\$T timeout 50 nextgen fake run --server "\$S" --authority "\$P" --node node-2 --dir $RD/f4 >$RD/f4.log 2>&1
cat $RD/f4.log
EOF
)
K4=$(sshA "sudo -n nextgen node node-2 --field key")
sshB 'sudo -n sh -c "kill -CONT \$(systemctl show -p MainPID --value nextgen-agent.service)"'
has "refused S0101 " || fail "the fake with another key was not refused S0101 while node-2 was live: $(say "$OUT" | tail -3 | mask)"
has "refused S0111 " || fail "the fake with another key was not refused S0111: $(say "$OUT" | tail -3 | mask)"
has "welcomed " && fail "the fake with another key was welcomed"
L111=$(say "$OUT" | grep -m1 '^refused S0111 ')
case $L111 in *"sudo ./nextgen/install node node-2 makes a new credential file"*) ;; *) fail "S0111 does not name sudo ./nextgen/install node node-2: $L111" ;; esac
[ "$K4" = "$KB" ] || fail "node-2's key changed under another key: $K4, was $KB"
i=0
until [ "$(sshB "sudo -n journalctl -u nextgen-agent.service -o cat | grep -c '^welcomed '")" -gt "$W0" ]; do
	i=$((i + 1)); [ $i -gt 30 ] && fail "B's real agent was not welcomed again within 60 s"
	sleep 2
done
say "  $(say "$OUT" | grep -c '^refused S0101 ') S0101 while node-2's session was live, then $(say "$OUT" | grep -c '^refused S0111 ') S0111; never welcomed; A's key for node-2 stayed $KB"
say "  ...$(say "$L111" | sed 's/.*\(A new key needs\)/\1/' | mask)"
say "  B's real agent, let go, was welcomed again with its own key"
say "PASS J.4 node-2's file with another node key is refused S0111, naming sudo ./nextgen/install node node-2, and the recorded key is unchanged"

step "J.5 a first enrolment after the enrol-by time is refused before any session; a node enrolled in time reconnects after it"
SINCE=$(sshA "date '+%Y-%m-%d %H:%M:%S'")
OUT=$(onB 2>&1 <<EOF
c=$RD/node-3.cred
S=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["server"])' \$c)
P=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["authority"])' \$c)
T=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["token"])' \$c)
rm -rf $RD/f3 && mkdir -p $RD/f3
NEXTGEN_TOKEN=\$T timeout 8 nextgen fake run --server "\$S" --authority "\$P" --node node-3 --dir $RD/f3 >$RD/f3.log 2>&1
echo "fake \$(grep -c '^welcomed ' $RD/f3.log)"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN=\$T nextgen debug bind --server "\$S" --authority "\$P" --node node-3 --dir $RD/f3 2>&1
EOF
)
[ "$(sv "$OUT" fake)" = 0 ] || fail "node-3 was welcomed after its enrol-by time"
case $OUT in *"upgrade refused: 401 Unauthorized: "*"error[A0100] node node-3's token was to enrol a first machine by "*"sudo ./nextgen/install node node-3"*) ;; *) fail "the answer to node-3 is not A0100 with the command: $(say "$OUT" | mask)" ;; esac
SRV=$(sshA "sudo -n journalctl -u nextgen-server.service --since '$SINCE' -o cat | grep -m1 '^node node-3: refused before its session'")
[ -n "$SRV" ] || fail "A's server printed no refusal of node-3 before its session"
N3=$(sshA "sudo -n nextgen node node-3 --field key 2>/dev/null")
[ -z "$N3" ] || fail "A records a key for node-3: $N3"
say "  node-3, past its enrol-by time: the fake on B never welcomed; A's server: $SRV"
say "  the answer, as B receives it: $(say "$OUT" | grep -o 'error\[A0100\][^,]*' | head -1)..."
# node-4: a 25 s file; a fake on B enrols within it, then reconnects after it with its own key.
OUT=$(sshA "cd $RD && sudo -n nextgen token add --file /etc/nextgen/tokens --node node-4 --expires 25s --out $RD/node-4.cred --server https://$ADDR_A:7643 --authority $PIN_A" 2>&1) || fail "token add node-4: $(say "$OUT" | mask)"
sshA "cat $RD/node-4.cred" | sshB "umask 077 && cat >$RD/node-4.cred" || fail "copying node-4.cred to B"
OUT=$(onB 2>&1 <<EOF
c=$RD/node-4.cred
S=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["server"])' \$c)
P=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["authority"])' \$c)
T=\$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["token"])' \$c)
left=\$(python3 -I -c 'import datetime, json, sys; t = datetime.datetime.fromisoformat(json.load(open(sys.argv[1]))["enrol_by"].replace("Z", "+00:00")); print(int((t - datetime.datetime.now(datetime.timezone.utc)).total_seconds()))' \$c)
rm -rf $RD/f5 && mkdir -p $RD/f5
NEXTGEN_TOKEN=\$T timeout 8 nextgen fake run --server "\$S" --authority "\$P" --node node-4 --dir $RD/f5 >$RD/f5a.log 2>&1
echo "first \$(grep -c '^welcomed ' $RD/f5a.log) with \$left s left"
sleep \$((left > 0 ? left + 2 : 2))
NEXTGEN_TOKEN=\$T timeout 8 nextgen fake run --server "\$S" --authority "\$P" --node node-4 --dir $RD/f5 >$RD/f5b.log 2>&1
past=\$(python3 -I -c 'import datetime, json, sys; t = datetime.datetime.fromisoformat(json.load(open(sys.argv[1]))["enrol_by"].replace("Z", "+00:00")); print(int((datetime.datetime.now(datetime.timezone.utc) - t).total_seconds()))' \$c)
echo "again \$(grep -c '^welcomed ' $RD/f5b.log) \$past s after"
EOF
)
case $(sv "$OUT" first) in 1*|2*) ;; *) fail "node-4 was not welcomed within its time: $(say "$OUT" | mask)" ;; esac
case $(sv "$OUT" again) in 1*|2*) ;; *) fail "node-4, enrolled in time, was not welcomed after its enrol-by time: $(say "$OUT" | mask)" ;; esac
say "  node-4 (a 25 s file): welcomed with $(sv "$OUT" first | sed 's/.* with //'), and welcomed again with the same key $(sv "$OUT" again | sed 's/^[0-9]* //')"
say "PASS J.5 a first enrolment after the enrol-by time is refused before any session (A0100, with sudo ./nextgen/install node NAME); a node enrolled in time reconnects after it"

step "J.7 install remove on B leaves nothing; token remove and node remove on A end node-2"
OUT=$(sshB "cd $RD && sudo -n ./nextgen/install remove" 2>&1) || fail "install remove on B: $(say "$OUT" | tail -5 | mask)"
need "removed what install added"
need "sudo nextgen token remove --file /etc/nextgen/tokens --node node-2, then sudo nextgen node remove node-2"
REMSAID=$(say "$OUT" | grep '^remove:' | mask)
B1=$(snapB)
[ "$B1" = "$B0" ] || fail "B after remove is not as before J.6: $(diff <(say "$B0") <(say "$B1") | mask)"
OUT=$(onA 2>&1 <<'EOF'
nextgen token remove --file /etc/nextgen/tokens --node node-2 && nextgen node remove node-2 && echo "ended $(nextgen node node-2 --field removed)"
for n in node-3 node-4; do nextgen token remove --file /etc/nextgen/tokens --node $n >/dev/null; done
nextgen node remove node-4 >/dev/null 2>&1
EOF
)
[ "$(sv "$OUT" ended)" = true ] || fail "node remove node-2 on A: $(say "$OUT" | tail -3 | mask)"
say "  B: $REMSAID"
say "  B after remove is as it was before J.6 (paths, unit files, loaded units, packages, users, links, nft tables, forwarding)"
say "  A: token remove --node node-2, then node remove node-2: node-2 removed"
say "PASS J.7 install remove on B leaves nothing of the join; on A node remove node-2 ends the node"

sshB "sudo -n rm -rf $RD" ; sshA "sudo -n rm -rf $RD"
PASSED=1
say ""
say "PASS all steps"
