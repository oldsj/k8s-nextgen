#!/usr/bin/env bash
# second-peers.sh: the control plane's half of the path between nodes, on fake nodes
# (plans/release-12.md, slice C). A node at protocol 16 publishes a key and an endpoint; each
# node is sent the peers its placements need and no others, an instance's callers on other
# nodes, and a backend's readiness on another node; a session below 16 is sent none of it;
# R0118 names an instance with no path to a node it needs.
#
#   scripts/second-peers.sh       # fake nodes on this machine, no machine
#   SECOND_PEERS_KEEP_GOING=1 scripts/second-peers.sh   # each step judged, for a break
#
# Three fake nodes, node-1 to node-3, each stating its endpoint (192.0.2.11 to .13, port
# 51820), and two tenants, a and b, with workloads of the same names. A gateway, home, is on
# node-1. The workloads are applied one at a time, each once the one before is placed, so the
# rule (least declared memory placed, ties by name) puts each where the script says:
#   a/db    1Gi    node-1   port 5432
#   a/web   256Mi  node-2   port 8080, the backend of route web on home
#   b/db    256Mi  node-3   port 5432
#   a/slow  128Mi  node-2   port 8080, listens on 9999 so it is never ready; route slow
#   b/front 256Mi  node-3   calls db (b's own, on node-3); in C.7 it calls api too
#   a/front 256Mi  node-2   calls db from C.3 (a's own, on node-1)
#   b/web   128Mi  node-3
#   b/api   128Mi  node-2   port 9000
# C.5 adds node-4 and a/mover (calls db), then removes node-4, and a/mover is placed again on
# node-3. C.6 adds node-5, held to protocol 15, and node-6, which publishes no key, with a/old
# and a/nokey, each a route's backend, then speaks 16 with a key on both, then deletes them and
# removes both nodes. C.8 runs a second control plane with one node, solo, stating 192.0.2.20.
#
# Each fake node writes every frame it receives to a file (--test-frames); the script reads
# the last set from it. What a set says of the path is summed up as sorted lines, each address
# named by its workload (a/web) or its node (node:node-1):
#   peer NODE instances NAME,...        caller of NAME: NAME from NODE ports P/tcp,...
#   ready NAME true|false
#
# It needs bash 3.2 and python3, and no jq or curl. It prints each step's result, and on any
# failure prints the step and exits 1; with SECOND_PEERS_KEEP_GOING=1 a step's checks of what a
# node is sent fail that step only, and the script goes on. Every nextgen command it runs is
# bounded. The server runs with the test hooks at time scale 10 (Silence 1.5 s, Expiry 3 s),
# and an undeclared read by a controller (C0101) fails the script.
#
# What it relies on from nextgen:
#   - `fake run --endpoint ADDR:PORT`, `--no-path`, `--protocol 10-15`, `--test-frames FILE`
#     (with NEXTGEN_TEST_HOOKS=1), and its line "path key K, endpoint E" at its start;
#   - `get node_session N --tenant root --field mesh_key|mesh_endpoint|id`, `history --id`
#     printing "rev ..." per revision and "  mesh_key = "K"";
#   - controller:sessions' decisions read "node N joined: first session, ...; for the path
#     between nodes, key K and endpoint E", and for a new key of the same agent "node N: the same
#     agent again, run R; for the path between nodes, key K and endpoint E";
#   - `node N --field address|path|peers|protocol`, and `node N` printing "  path         ...";
#   - `view workload W --field address|ready|instance.node|instance.state|diagnosis.code|
#     diagnosis.line`, `decisions --from I --kind K [--count]`, `token remove`, `node remove`;
#   - `view workload W` printing its diagnosis's help as "    help: ...";
#   - controller:diagnoses' decision "W: its instance's node has a path to every node it needs,
#     or needs none now; R0118 ends".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
STEP="" PASSED=0 OUT="" CODE=0 PID="" PID2="" NODEPIDS="" STEPFAIL=0 FAILS=""
BOUND=${PEERS_BOUND:-30}
KEEP=${SECOND_PEERS_KEEP_GOING:-}

step() { STEP=$1 STEPFAIL=0; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	[ -n "${WORK:-}" ] && say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
# miss: a check of what a node is sent failed. It fails the script, or with KEEP only the step.
miss() {
	[ -n "$KEEP" ] || fail "$*"
	say "MISS in step \"$STEP\": $*"
	STEPFAIL=1
}
# ok TEXT: a line that says what the step showed, unless one of its checks missed.
ok() { [ "$STEPFAIL" = 0 ] && say "$*"; return 0; }
# pass LINE: the step's PASS line, unless one of its checks missed.
pass() {
	if [ "$STEPFAIL" = 0 ]; then say "PASS $1"; else say "FAIL ${1%% *}"; FAILS="$FAILS ${1%% *}"; fi
}

bounded() {
	local secs=$1 p i=0
	shift
	"$@" <&0 >"$WORK/cmd.out" 2>&1 & # stdin given, or a job in the background reads /dev/null
	p=$!
	while kill -0 "$p" 2>/dev/null; do
		i=$((i + 1))
		if [ $i -gt $((secs * 50)) ]; then
			kill -9 "$p" 2>/dev/null
			wait "$p" 2>/dev/null
			OUT=$(cat "$WORK/cmd.out")
			CODE=124
			return
		fi
		sleep 0.02
	done
	wait "$p"
	CODE=$?
	OUT=$(cat "$WORK/cmd.out")
}
# nx WANT ARGS...: nextgen ARGS with the owner's token on the control plane in $D.
nx() {
	local want=$1
	shift
	bounded "$BOUND" env NEXTGEN_TOKEN="$OWNER" "$BIN" "$@" --dir "$D"
	[ "$CODE" = 124 ] && fail "nextgen $* did not return within $BOUND s"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
untilok() {
	local n=$(($1 * 10))
	shift
	until nx any "$@" && [ "$CODE" = 0 ]; do
		n=$((n - 1))
		[ $n -le 0 ] && fail "nextgen $* did not succeed in time: $OUT"
		sleep 0.1
	done
}
vf() { nx 0 view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3" "$4")
		[ "$got" = "$5" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2/$3: $4 is \"$got\" after $1 s, want \"$5\""
		sleep 0.1
	done
}
last() { nx 0 status --field last; say "$OUT"; }

WORK=$(mktemp -d "$TMPROOT/second-peers.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
SCALE=10
D=$WORK/main TOK=$WORK/tokens
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p
	for p in $NODEPIDS $PID $PID2; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

cat >"$WORK/peers.py" <<'PY'
import json, re, sys

cmd, args = sys.argv[1], sys.argv[2:]

def frames(path):
    out = []
    try:
        f = open(path, "rb")
    except FileNotFoundError:
        return out
    for raw in f:
        raw = raw.rstrip(b"\n")
        try:
            m = json.loads(raw)
        except ValueError:
            continue  # a line still being written
        out.append((next(iter(m)), m, raw.decode()))
    return out

def assigns(path):
    return [(m["assign"], raw) for k, m, raw in frames(path) if k == "assign"]

def names(path):
    n = {}
    for line in open(path):
        p = line.split()
        if len(p) == 2:
            n[p[0]] = p[1]
    return n

def summary(a, nm):
    name = lambda x: nm.get(x, x)
    lines = []
    for p in a.get("peers") or []:
        lines.append("peer %s instances %s" % (p["name"], ",".join(sorted(name(x) for x in p["instances"])) or "none"))
    for i in a.get("instances") or []:
        for c in i.get("callers") or []:
            ports = ",".join("%d/%s" % (q["port"], q["protocol"]) for q in c["ports"])
            lines.append("caller of %s: %s from %s ports %s" % (name(i["address"]), name(c["address"]), c["node"], ports))
    for g in a.get("gateways") or []:
        for r in g.get("routes") or []:
            for b in r.get("backends") or []:
                if "ready" in b:
                    lines.append("ready %s %s" % (name(b["address"]), "true" if b["ready"] else "false"))
    return sorted(lines)

if cmd == "sum":  # sum FRAMES NAMES: the last set's path, one line, or "nothing"
    a = assigns(args[0])
    print("; ".join(summary(a[-1][0], names(args[1]))) or "nothing" if a else "no set yet")
elif cmd == "detail":  # detail FRAMES: each peer of the last set, with its key, endpoint and node address
    a = assigns(args[0])
    for p in (a[-1][0].get("peers") or []) if a else []:
        print(p["name"], p["public_key"], p["endpoint"], p["node_address"])
elif cmd == "keys":  # keys FRAMES: which of peers, callers and ready the last set holds, as sent
    a = assigns(args[0])
    print(" ".join(k for k in ("peers", "callers", "ready") if a and '"%s":' % k in a[-1][1]) or "none")
elif cmd == "anykeys":  # anykeys FRAMES: which of them any set in the file holds, as sent
    raws = [raw for _, raw in assigns(args[0])]
    print(" ".join(k for k in ("peers", "callers", "ready") if any('"%s":' % k in r for r in raws)) or "none")
elif cmd == "backends":  # backends FRAMES NAMES HOST: each backend of the route at HOST in the last set
    a, nm = assigns(args[0]), names(args[1])
    for g in (a[-1][0].get("gateways") or []) if a else []:
        for r in g.get("routes") or []:
            if r["host"] == args[2]:
                for b in r.get("backends") or []:
                    print(nm.get(b["address"], b["address"]), "ready", ("true" if b["ready"] else "false") if "ready" in b else "absent")
elif cmd == "count":  # count FRAMES: how many sets the file holds
    print(len(assigns(args[0])))
elif cmd == "owners":  # owners FRAMES FROM ADDR: from set FROM on, the peers that allow ADDR, set by set, runs collapsed
    seq = []
    for a, _ in assigns(args[0])[int(args[1]):]:
        o = "+".join(p["name"] for p in a.get("peers") or [] if args[2] in p["instances"]) or "none"
        if not seq or seq[-1] != o:
            seq.append(o)
    print(" > ".join(seq))
elif cmd == "frames":  # frames F16 F15: the first session in each, byte for byte, but for what differs by design
    def sessions(path):
        ss, before = [], 0
        for k, m, raw in frames(path):
            if k == "welcome":
                ss.append([])
            if not ss:
                continue
            ss[-1].append((k, raw))
        return ss
    heads = {
        "welcome": (r'^\{"welcome":\{"session":\{"gen":\d+,"term":\d+,"n":\d+\}', '{"welcome":{"session":S'),
        "assign": (r'^\{"assign":\{"session":\{"gen":\d+,"term":\d+,"n":\d+\},"version":\d+,', '{"assign":{"session":S,"version":V,'),
        "ack": (r'^\{"ack":\{"session":\{"gen":\d+,"term":\d+,"n":\d+\},"seq":\d+,', '{"ack":{"session":S,"seq":Q,'),
        "ping": (r'^\{"ping":\{"tick":\d+\}\}$', '{"ping":{"tick":T}}'),
    }
    def mask(k, s):
        if k in heads:
            m, n = re.subn(heads[k][0], heads[k][1], s)
            if n != 1:
                sys.exit("frames: a %s frame of another layout: %s" % (k, s[:200]))
            s = m
        if k == "welcome":
            m, n = re.subn(r',"protocol":\d+,', ',"protocol":P,', s)
            if n != 1:
                sys.exit("frames: a welcome without one protocol: %s" % s[:200])
            s = m
        return s
    s16, s15 = sessions(args[0]), sessions(args[1])
    if not s16 or not s15:
        sys.exit("frames: want a session in each file, have %d and %d" % (len(s16), len(s15)))
    a, b = s16[0], s15[0]
    ma, mb = [(k, mask(k, s)) for k, s in a], [(k, mask(k, s)) for k, s in b]
    bad = []
    if '"protocol":16,' not in a[0][1] or '"protocol":15,' not in b[0][1]:
        bad.append("the sessions are not at 16 and at 15: %s / %s" % (a[0][1][:160], b[0][1][:160]))
    seen = set(s for _, s in mb)
    bad += ["a frame at 16 that is not one sent at 15: " + s[:300] for _, s in ma if s not in seen]
    for k in ("peers", "callers", "ready"):
        bad += ["a frame at 16 holds %s: %s" % (k, s[:300]) for _, s in a if '"%s":' % k in s]
    sa, sb = [s for k, s in ma if k == "assign"], [s for k, s in mb if k == "assign"]
    if not sa or not sb or sa[-1] != sb[-1]:
        bad.append("the last set at 16 is not the last set at 15, byte for byte")
    for name, fs in (("16", a), ("15", b)):
        for k in ("welcome", "assign", "ack", "ping"):
            if not any(x == k for x, _ in fs):
                bad.append("the session at %s has no %s frame to compare" % (name, k))
    count = lambda fs: ", ".join("%d %s" % (sum(1 for k, _ in fs if k == x), x) for x in sorted(set(k for k, _ in fs)))
    print("at 16: %d frames (%s); at 15: %d frames (%s); the last set %d bytes" % (len(a), count(a), len(b), count(b), len(sa[-1]) if sa else 0))
    for x in bad:
        print("DIFFERS " + x)
    sys.exit(1 if bad else 0)
else:
    sys.exit("peers.py: unknown command " + cmd)
PY
py() { python3 -I "$WORK/peers.py" "$@"; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), fake nodes"

ALL="node-1 node-2 node-3 node-4 node-5 node-6"
OWNER=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
[ -n "$OWNER" ] || fail "token add printed no token"
for n in $ALL; do
	t=$("$BIN" token add --file "$TOK" --node "$n" | tail -1)
	[ -n "$t" ] || fail "token add --node $n printed no token"
	eval "TOKEN_${n//-/_}=\$t"
done
mkdir -p "$D"

STEP=setup
# server DIR TOKENS: a control plane with the test hooks; URL is its address, and PID or PID2
# its process.
server() {
	local i=0
	rm -f "$1/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$1" --tokens "$2" --secret-key "$1.secrets.key" --time-scale "$SCALE" >>"$1.out" 2>>"$1.err" &
	if [ "$1" = "$D" ] && [ -z "$PID" ]; then PID=$!; else PID2=$!; fi
	until [ -f "$1/nextgen.addr" ]; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$1.err")"
		sleep 0.1
	done
	URL="http://$(cat "$1/nextgen.addr")"
}
server "$D" "$TOK"
SCRIPT="slow=listen:9999"
# ep NAME: the endpoint NAME's fake node states: 192.0.2.11 to .16 for node-1 to node-6, .20 for solo.
ep() { case $1 in node-*) say "192.0.2.1${1#node-}:51820" ;; *) say "192.0.2.20:51820" ;; esac; }
# fakenode NAME [ARGS...]: NAME's fake node on its own state directory, stating its endpoint,
# each frame it receives appended to $WORK/NAME.frames.
fakenode() {
	local n=$1 tok p
	shift
	eval "tok=\$TOKEN_${n//-/_}"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$tok" "$BIN" fake run --server "$URL" --node "$n" --dir "$WORK/$n" --script "$SCRIPT" \
		--time-scale "$SCALE" --endpoint "$(ep "$n")" --test-frames "$WORK/$n.frames" "$@" >>"$WORK/$n.log" 2>&1 &
	p=$!
	eval "PID_${n//-/_}=$p"
	NODEPIDS="$NODEPIDS $p"
}
stopnode() {
	local p
	eval "p=\${PID_${1//-/_}:-}"
	[ -n "$p" ] || return 0
	kill -9 "$p" 2>/dev/null
	wait "$p" 2>/dev/null
	eval "PID_${1//-/_}="
}
nodepid() { eval "say \${PID_${1//-/_}:-}"; }
sessno() { nx any node "$1" --field session; [ "$CODE" = 0 ] && say "$OUT"; }
# session SECS NODE [NOT]: wait until NODE has a session, and not session NOT.
session() {
	local end=$((SECONDS + $1)) s
	while :; do
		s=$(sessno "$2")
		[ -n "$s" ] && [ "$s" != "${3:-}" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "node $2 has no new session after $1 s: $(tail -3 "$WORK/$2.log")"
		sleep 0.1
	done
}
keyof() { sed -n 's/^path key \([^,]*\), endpoint .*/\1/p' "$WORK/$1.log" | tail -1; }
nsf() { nx 0 get node_session "$1" --tenant root --field "$2"; say "$OUT"; }

# The names of addresses, for reading a set: each workload's instance by T/W, each node by
# node:N. WLS is every workload applied, as T/W.
WLS=""
mapnames() {
	local tw n
	: >"$WORK/names"
	for tw in $WLS; do
		nx any view workload "${tw#*/}" --tenant "${tw%%/*}" --field address
		[ "$CODE" = 0 ] && [ -n "$OUT" ] && say "$OUT $tw" >>"$WORK/names"
	done
	for n in $ALL; do
		nx any node "$n" --field address
		[ "$CODE" = 0 ] && [ -n "$OUT" ] && say "$OUT node:$n" >>"$WORK/names"
	done
}
summ() { py sum "$WORK/$1.frames" "$WORK/names"; }
# expect NODE WANT: within 20 s, NODE's last set says WANT of the path.
expect() {
	local end=$((SECONDS + 20)) got
	while :; do
		got=$(summ "$1")
		[ "$got" = "$2" ] && { say "    $1: $got"; return 0; }
		if [ "$SECONDS" -ge "$end" ]; then
			miss "node $1's last set says
      $got
    want
      $2"
			return 1
		fi
		sleep 0.2
	done
}

IMG=docker.io/library/busybox:1.37
# put T W NODE FIELDS: apply workload W in tenant T, wait until it is placed, and check it is on NODE.
put() {
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","user":"1000"%s}}]}' "$2" "$IMG" "$4" >"$WORK/w.json"
	nx 0 apply -f "$WORK/w.json" --tenant "$1"
	need committed "apply of $1/$2"
	waitv 30 "$1" "$2" instance.state placed
	[ "$(vf "$1" "$2" instance.node)" = "$3" ] || fail "$1/$2 is on node $(vf "$1" "$2" instance.node), want $3"
	case " $WLS " in *" $1/$2 "*) ;; *) WLS="$WLS $1/$2" ;; esac
}
# edge NODE: a domain whose certificate is never issued, and the gateway home on NODE (root).
edge() {
	printf '{"changes":[{"op":"put","kind":"domain","name":"cf","fields":{"domain":"cf.example.com","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k","directory":"https://127.0.0.1:1/directory"}},{"op":"put","kind":"gateway","name":"home","fields":{"node":"%s","address":"192.0.2.10"}}]}' "$1"
}
route() {
	printf '{"changes":[{"op":"put","kind":"route","name":"%s","fields":{"host":"%s.cf.example.com","to":"%s","port":8080,"who":"public","gateway":"home"}}]}' "$1" "$1" "$1" >"$WORK/r.json"
	nx 0 apply -f "$WORK/r.json" --tenant a
	need committed "apply of route $1"
}

# ======================================================================================
step "C.1 each node's node_session records its mesh key and endpoint"
for n in node-1 node-2 node-3; do fakenode "$n"; done
for n in node-1 node-2 node-3; do session 20 "$n"; done
nx 0 decisions --from 1.0 --kind node_session
DEC=$OUT
for n in node-1 node-2 node-3; do
	k=$(keyof "$n") e=$(ep "$n")
	[ ${#k} = 44 ] || fail "$n printed no key: $(head -3 "$WORK/$n.log")"
	[ "$(nsf "$n" mesh_key)" = "$k" ] || fail "node_session $n reads mesh_key \"$(nsf "$n" mesh_key)\", want the key its fake node printed, $k"
	[ "$(nsf "$n" mesh_endpoint)" = "$e" ] || fail "node_session $n reads mesh_endpoint \"$(nsf "$n" mesh_endpoint)\", want $e"
	c=$(say "$DEC" | grep -c "node $n joined: first session, ")
	[ "$c" = 1 ] || fail "$c decisions record $n's first join, want 1: $DEC"
	say "$DEC" | grep "node $n joined: first session, " | grep -qF "; for the path between nodes, key $k and endpoint $e" ||
		fail "the decision that records $n's join does not name its key and endpoint: $(say "$DEC" | grep "node $n ")"
	[ "$(say "$DEC" | grep -c "node $n[:; ]")" = 1 ] || fail "more than one decision writes $n's node_session: $DEC"
	nx 0 history --id "$(nsf "$n" id)"
	[ "$(say "$OUT" | grep -c '^rev ')" = 1 ] || fail "node_session $n has more than one revision: $OUT"
	need "  mesh_key = \"$k\"" "history of node_session $n"
	need "  mesh_endpoint = \"$e\"" "history of node_session $n"
	say "    $n: key $k, endpoint $e, in its first join's one decision and revision"
done
# The same Hello again: node-2's fake node is stopped past the silence and goes on, so the
# same process opens a new session with the same key and endpoint.
I0=$(last) S0=$(sessno node-2)
kill -STOP "$(nodepid node-2)"
sleep 2.5
kill -CONT "$(nodepid node-2)"
session 20 node-2 "$S0"
nx 0 decisions --from "$I0" --kind node_session --count
[ "$OUT" = 0 ] || fail "$OUT node_session decisions written when node-2 opened session $(sessno node-2) with the same Hello"
say "    node-2: session $S0, then $(sessno node-2) from the same process: no decision"
# A new key: node-2's fake node is started again on its state directory, so the same agent
# (incarnation, node key) publishes a key made for the new run.
K2=$(keyof node-2) I1=$(last) S1=$(sessno node-2)
stopnode node-2
fakenode node-2
session 30 node-2 "$S1"
K2b=$(keyof node-2)
[ -n "$K2b" ] && [ "$K2b" != "$K2" ] || fail "node-2's fake node printed no new key: $K2 then $K2b"
nx 0 decisions --from "$I1" --kind node_session
[ "$(say "$OUT" | grep -c .)" = 1 ] || fail "want one node_session decision for node-2's new key, have: $OUT"
need "node node-2: the same agent again, run " "the decision for node-2's new key"
need "; for the path between nodes, key $K2b and endpoint $(ep node-2)" "the decision for node-2's new key"
say "    $(say "$OUT" | sed 's/^[^ ]* //' | cut -c1-220)"
[ "$(nsf node-2 mesh_key)" = "$K2b" ] || fail "node_session node-2 reads mesh_key $(nsf node-2 mesh_key), want $K2b"
nx 0 history --id "$(nsf node-2 id)"
[ "$(say "$OUT" | grep -c '^rev ')" = 2 ] || fail "node_session node-2 has not two revisions: $OUT"
need "  mesh_key = \"$K2b\"" "history of node_session node-2"
say "PASS C.1 each node's node_session records its mesh key and endpoint in one decision, shown in history; the same Hello again writes nothing; a new key writes one decision"

# ======================================================================================
step "C.2 a route on node-1's gateway to an instance on node-2"
printf '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"made by scripts/second-peers.sh"}},{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/second-peers.sh"}}]}' >"$WORK/t.json"
nx 0 apply -f "$WORK/t.json" --tenant root
nx 0 secret set tsig --tenant root <<<"bm90LWEtcmVhbC10c2lnLWtleQ=="
edge node-1 >"$WORK/edge.json"
nx 0 apply -f "$WORK/edge.json" --tenant root
put a db node-1 ',"memory":"1Gi","ports":[{"port":5432}]'
put a web node-2 ',"memory":"256Mi","ports":[{"port":8080}]'
put b db node-3 ',"memory":"256Mi","ports":[{"port":5432}]'
put a slow node-2 ',"memory":"128Mi","ports":[{"port":8080}],"ready_within":"600s"'
put b front node-3 ',"memory":"256Mi","ports":[{"port":8080}],"calls":["db"]'
put a front node-2 ',"memory":"256Mi","ports":[{"port":8080}]'
put b web node-3 ',"memory":"128Mi","ports":[{"port":8080}]'
put b api node-2 ',"memory":"128Mi","ports":[{"port":9000}]'
say "    placed: a/db on node-1; a/web, a/slow, a/front, b/api on node-2; b/db, b/front, b/web on node-3"
waitv 30 a web ready ready
mapnames
route web
expect node-1 "peer node-2 instances a/web; ready a/web true"
expect node-2 "caller of a/web: node:node-1 from node-1 ports 8080/tcp; peer node-1 instances none"
# Each peer as sent: the other node's recorded key and endpoint, and its node address.
for pair in "node-1 node-2" "node-2 node-1"; do
	set -- $pair
	got=$(py detail "$WORK/$1.frames")
	nx 0 node "$2" --field address
	want="$2 $(nsf "$2" mesh_key) $(nsf "$2" mesh_endpoint) $OUT"
	[ "$got" = "$want" ] || miss "node $1 is sent peer \"$got\", want \"$want\""
done
ok "    each peer carries the other node's recorded key, endpoint and node address"
route slow
expect node-1 "peer node-2 instances a/slow,a/web; ready a/slow false; ready a/web true"
expect node-2 "caller of a/slow: node:node-1 from node-1 ports 8080/tcp; caller of a/web: node:node-1 from node-1 ports 8080/tcp; peer node-1 instances none"
[ "$(vf a web ready)" = ready ] || miss "a/web reads ready \"$(vf a web ready)\", and node-1 is sent it ready"
[ "$(vf a slow ready)" != ready ] || miss "a/slow reads ready, and node-1 is sent it not ready"
ok "    a/web reads $(vf a web ready) and a/slow $(vf a slow ready), as node-2 last reported them"
pass "C.2 a route on node A's gateway to an instance on node B: A is sent B as a peer allowing B's node address and that instance alone; B is sent A allowing A's node address alone, and the instance's assignment names A's node address as a caller on the route's port; the backend carries ready as B last reported it"

# ======================================================================================
step "C.3 a declared call from an instance on node-2 to one on node-1"
put a front node-2 ',"memory":"256Mi","ports":[{"port":8080}],"calls":["db"]'
mapnames
expect node-2 "caller of a/slow: node:node-1 from node-1 ports 8080/tcp; caller of a/web: node:node-1 from node-1 ports 8080/tcp; peer node-1 instances a/db"
expect node-1 "caller of a/db: a/front from node-2 ports 5432/tcp; peer node-2 instances a/front,a/slow,a/web; ready a/slow false; ready a/web true"
pass "C.3 a declared call from an instance on B to one on A: B is sent A as a peer allowing the callee; the callee's assignment names the caller's address and node, with the callee's ports"

# ======================================================================================
step "C.4 node-3 has a call (b/front to b/db) but nothing across"
expect node-3 "nothing"
k=$(py keys "$WORK/node-3.frames")
[ "$k" = none ] || miss "node-3's last set holds $k, as sent"
ok "    node-3's last set holds no peers, callers or ready, as sent; node-1 and node-2 name no peer node-3 (above)"
pass "C.4 a node with no call, caller or route across is sent no peer"

# ======================================================================================
step "C.5 a/mover on node-4, placed again on node-3 when node-4 is removed"
fakenode node-4
session 20 node-4
put a mover node-4 ',"memory":"256Mi","ports":[{"port":8080}],"calls":["db"]'
mapnames
expect node-1 "caller of a/db: a/front from node-2 ports 5432/tcp; caller of a/db: a/mover from node-4 ports 5432/tcp; peer node-2 instances a/front,a/slow,a/web; peer node-4 instances a/mover; ready a/slow false; ready a/web true"
expect node-4 "peer node-1 instances a/db"
MA=$(vf a mover address)
N1=$(py count "$WORK/node-1.frames")
"$BIN" token remove --file "$TOK" --node node-4 >/dev/null || fail "token remove --node node-4"
untilok 10 node remove node-4
waitv 30 a mover instance.node node-3
waitv 30 a mover instance.state placed
MB=$(vf a mover address)
mapnames
expect node-1 "caller of a/db: a/front from node-2 ports 5432/tcp; caller of a/db: a/mover from node-3 ports 5432/tcp; peer node-2 instances a/front,a/slow,a/web; peer node-3 instances a/mover; ready a/slow false; ready a/web true"
expect node-3 "peer node-1 instances a/db"
expect node-2 "caller of a/slow: node:node-1 from node-1 ports 8080/tcp; caller of a/web: node:node-1 from node-1 ports 8080/tcp; peer node-1 instances a/db"
O=$(py owners "$WORK/node-1.frames" "$N1" "$MB")
case $O in
*+*) miss "a set sent to node-1 allows a/mover's address in two peers: $O" ;;
"node-4 > node-3" | "node-4 > none > node-3" | "none > node-3") ;;
*) miss "the peers node-1 was sent allowing a/mover's address, set by set: $O" ;;
esac
say "    a/mover's address $([ "$MA" = "$MB" ] && say "is kept" || say "moved from $MA to $MB"); the peers of node-1 that allow it, set by set: $O"
stopnode node-4
pass "C.5 an instance placed again on another node leaves the old node's allowed addresses and enters the new one's in the next set each node is sent"

# ======================================================================================
step "C.6 node-5 held to 15, and node-6 at 16 with no key"
fakenode node-5 --protocol 10-15
fakenode node-6 --no-path
session 20 node-5
session 20 node-6
put a old node-5 ',"memory":"256Mi","ports":[{"port":8080}]'
put a nokey node-6 ',"memory":"256Mi","ports":[{"port":8080}]'
mapnames
route old
route nokey
waitv 30 a old ready ready
waitv 30 a nokey ready ready
C5N1="caller of a/db: a/front from node-2 ports 5432/tcp; caller of a/db: a/mover from node-3 ports 5432/tcp; peer node-2 instances a/front,a/slow,a/web; peer node-3 instances a/mover; ready a/slow false; ready a/web true"
# node-1 is sent both routes' backends, without ready, and no peer for either node.
end=$((SECONDS + 20))
until [ "$(py backends "$WORK/node-1.frames" "$WORK/names" old.cf.example.com)" = "a/old ready absent" ] &&
	[ "$(py backends "$WORK/node-1.frames" "$WORK/names" nokey.cf.example.com)" = "a/nokey ready absent" ]; do
	[ "$SECONDS" -ge "$end" ] && { miss "node-1's last set gives old: $(py backends "$WORK/node-1.frames" "$WORK/names" old.cf.example.com); nokey: $(py backends "$WORK/node-1.frames" "$WORK/names" nokey.cf.example.com)"; break; }
	sleep 0.2
done
expect node-1 "$C5N1"
k=$(py anykeys "$WORK/node-5.frames")
[ "$k" = none ] || miss "node-5, at 15, was sent $k"
expect node-6 "nothing"
for n in node-1 node-2 node-3 node-6; do
	case $(summ "$n") in *node-5* | *node-6* | *a/old* | *a/nokey*) miss "node $n is sent: $(summ "$n")" ;; esac
done
ok "    node-1 is sent old's and nokey's backends without ready; nobody is sent node-5 or node-6; node-5's sets hold none of the path's fields"
waitv 30 a old diagnosis.code R0118
waitv 30 a nokey diagnosis.code R0118
L5=$(vf a old diagnosis.line) L6=$(vf a nokey diagnosis.line)
case $L5 in *"old's instance on node node-5 has no path to node node-1: node node-5's agent speaks node protocol 15, below 16"*) ;; *) fail "old's R0118 reads: $L5" ;; esac
case $L6 in *"nokey's instance on node node-6 has no path to node node-1: node node-6 published no key: its agent found no WireGuard (the wireguard-tools package or the kernel's module)"*) ;; *) fail "nokey's R0118 reads: $L6" ;; esac
say "    $L5"
say "    $L6"
# The help names the node the reason names, here the instance's own, not the node it needs
# (plans/release-12.md, "Build log: tidy").
for wn in nokey:node-6 old:node-5; do
	nx 0 view workload "${wn%%:*}" --tenant a
	H=$(say "$OUT" | sed -n 's/^    help: //p')
	case $H in *"install this release on node ${wn#*:}, "*"; nextgen node ${wn#*:} shows what it published") ;; *) fail "${wn%%:*}'s R0118 help does not name node ${wn#*:}, the node its reason names: $H" ;; esac
done
say "    old's help: $H"
nx 0 node node-5
say "$OUT" | grep '^  path' | sed 's/^ */    node-5: /'
need "  path         none: node node-5's agent speaks node protocol 15, below 16" "node node-5"
nx 0 node node-6
need "  path         none: node node-6 published no key" "node node-6"
# Both speak 16 with a key: R0118 ends on each, lifted, and node-1 is sent both as peers.
I6=$(last) S5=$(sessno node-5) S6=$(sessno node-6)
stopnode node-5
stopnode node-6
fakenode node-5
fakenode node-6
session 30 node-5 "$S5"
session 30 node-6 "$S6"
waitv 30 a old diagnosis.code ""
waitv 30 a nokey diagnosis.code ""
nx 0 decisions --from "$I6" --controller controller:diagnoses --tenant a
for w in old nokey; do
	need "workload $w: $w: its instance's node has a path to every node it needs, or needs none now; R0118 ends" "controller:diagnoses' decisions once node-5 and node-6 speak 16 with a key"
done
say "    $(say "$OUT" | grep -F 'workload old: old: its instance' | sed 's/^[^ ]* //' | cut -c1-220)"
expect node-1 "caller of a/db: a/front from node-2 ports 5432/tcp; caller of a/db: a/mover from node-3 ports 5432/tcp; peer node-2 instances a/front,a/slow,a/web; peer node-3 instances a/mover; peer node-5 instances a/old; peer node-6 instances a/nokey; ready a/nokey true; ready a/old true; ready a/slow false; ready a/web true"
expect node-5 "caller of a/old: node:node-1 from node-1 ports 8080/tcp; peer node-1 instances none"
pass "C.6 a node held to 15, and one at 16 with no key: neither is anyone's peer; a backend there is sent without ready; R0118 names both nodes and why, and ends once the node speaks 16 with a key"
# Back to three nodes: old and nokey deleted with their routes, node-5 and node-6 removed.
printf '{"changes":[{"op":"delete","kind":"route","name":"old"},{"op":"delete","kind":"route","name":"nokey"},{"op":"delete","kind":"workload","name":"old"},{"op":"delete","kind":"workload","name":"nokey"}]}' >"$WORK/del.json"
nx 0 apply -f "$WORK/del.json" --tenant a
for n in node-5 node-6; do
	"$BIN" token remove --file "$TOK" --node "$n" >/dev/null || fail "token remove --node $n"
	untilok 10 node remove "$n"
	stopnode "$n"
done
WLS=$(say "$WLS" | sed 's| a/old||; s| a/nokey||')

# ======================================================================================
step "C.7 three nodes and two tenants; b/front now calls db and api"
put b front node-3 ',"memory":"256Mi","ports":[{"port":8080}],"calls":["db","api"]'
mapnames
expect node-1 "$C5N1"
expect node-2 "caller of a/slow: node:node-1 from node-1 ports 8080/tcp; caller of a/web: node:node-1 from node-1 ports 8080/tcp; caller of b/api: b/front from node-3 ports 9000/tcp; peer node-1 instances a/db; peer node-3 instances b/front"
expect node-3 "peer node-1 instances a/db; peer node-2 instances b/api"
ok "    a/front and b/front each call db: a's is a/db on node-1, b's is b/db on node-3, and neither crosses into the other tenant; b/db and b/web are in no list"
pass "C.7 three nodes and two tenants: each pair is told only what it needs, and no instance of tenant b is in a peer or a caller list because of tenant a's calls"

# ======================================================================================
step "C.8 one node alone, at 16 with a key and at 15"
D1=$D D=$WORK/solo-cp TOK2=$WORK/tokens2
mkdir -p "$D"
OWNER1=$OWNER
OWNER=$("$BIN" token add --file "$TOK2" --person owner --role admin | tail -1)
TOKEN_solo=$("$BIN" token add --file "$TOK2" --node solo | tail -1)
[ -n "$OWNER" ] && [ -n "$TOKEN_solo" ] || fail "token add printed no token"
URL1=$URL
server "$D" "$TOK2"
fakenode solo
session 20 solo
printf '{"changes":[{"op":"put","kind":"tenant","name":"s","fields":{"description":"made by scripts/second-peers.sh"}}]}' >"$WORK/t.json"
nx 0 apply -f "$WORK/t.json" --tenant root
nx 0 secret set tsig --tenant root <<<"bm90LWEtcmVhbC10c2lnLWtleQ=="
edge solo >"$WORK/edge2.json"
nx 0 apply -f "$WORK/edge2.json" --tenant root
printf '{"changes":[{"op":"put","kind":"workload","name":"web","fields":{"image":"%s","user":"1000","ports":[{"port":8080}]}},{"op":"put","kind":"workload","name":"api","fields":{"image":"%s","user":"1000","ports":[{"port":9000}],"calls":["web"]}},{"op":"put","kind":"route","name":"web","fields":{"host":"web.cf.example.com","to":"web","port":8080,"who":"public","gateway":"home"}}]}' "$IMG" "$IMG" >"$WORK/s.json"
nx 0 apply -f "$WORK/s.json" --tenant s
waitv 30 s web ready ready
waitv 30 s api ready ready
[ "$(nsf solo mesh_key)" = "$(keyof solo)" ] || fail "node_session solo does not read the key its fake node printed"
# The session at 16 with a key, then the same node held to 15, each in a frames file of its own.
for p in 16 15; do
	S=$(sessno solo)
	stopnode solo
	if [ "$p" = 15 ]; then
		fakenode solo --protocol 10-15 --test-frames "$WORK/solo.$p"
	else
		fakenode solo --protocol 10-16 --test-frames "$WORK/solo.$p"
	fi
	session 30 solo "$S"
	sleep 2
	nx 0 node solo --field protocol
	[ "$OUT" = "$p" ] || fail "solo's session is at protocol $OUT, want $p"
	if [ "$p" = 16 ]; then
		# At 16 solo has a path as far as the control plane knows: its key and endpoint recorded.
		[ "$(nsf solo mesh_key)" = "$(keyof solo)" ] && [ "$(nsf solo mesh_endpoint)" = "$(ep solo)" ] ||
			fail "node_session solo reads key \"$(nsf solo mesh_key)\" and endpoint \"$(nsf solo mesh_endpoint)\", want $(keyof solo) and $(ep solo)"
		nx 0 node solo --field path
		[ "$OUT" = ready ] || fail "node solo's path reads \"$OUT\" at 16 with a key and an endpoint, want ready"
	fi
done
[ -z "$(nsf solo mesh_key)" ] || fail "node_session solo still reads a key once held to 15"
stopnode solo
py frames "$WORK/solo.16" "$WORK/solo.15" >"$WORK/frames.out" 2>&1 || miss "$(cat "$WORK/frames.out")"
say "    $(head -1 "$WORK/frames.out")"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "the one-node control plane's status undeclared_reads is $OUT"
pass "C.8 one node alone at 16 with a key is sent no peer and no caller: its frames are byte for byte what it is sent at 15"

STEP=end
D=$D1 OWNER=$OWNER1 URL=$URL1
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
say "PASS status reads undeclared_reads 0"
if [ -n "$FAILS" ]; then
	say ""
	say "second-peers.sh: FAILED:$FAILS"
	exit 1
fi
PASSED=1
say ""
say "second-peers.sh: 8 of 8 passed"
