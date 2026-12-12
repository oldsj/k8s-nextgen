#!/usr/bin/env bash
# groups.sh: a route narrowed to groups (plans/home-cluster.md, 1.3, and "Build log: 1.3"). A
# signed-in route may list groups (release 9): the gateway admits a signed-in person only if
# the identity provider's groups claim lists them in one of the route's groups, and answers
# 403 on a page that names no group otherwise. Plan says in words who a route admits, and
# refuses groups on a route that is not signed-in (P0524). The route reaches the gateway in the
# node's snapshot with its groups (node protocol version 13); a node whose session speaks an
# earlier version is not sent the route at all.
#
#   scripts/groups.sh                                   # fake node steps; real steps if GROUPS_SSH is set
#   . ../local.env; GROUPS_SSH=$MICROVM_SSH scripts/groups.sh
#   NEXTGEN_R8=/path/to/a-release-8-nextgen ...         # the store's first server; else built from R8_REF
#   GROUPS_NO_R8=1 ...                                  # no release 8 store
#   NEXTGEN_LINUX=/path/to/a-linux-nextgen GROUPS_NO_FAKE=1 ...   # the real steps alone, with a
#                                                       # prebuilt binary (for a break of the gateway)
#
# The fake node steps run on this machine with `nextgen fake run` and the test provider
# (`nextgen debug oidc-provider`) on loopback: a store made by release 8 with a signed-in route,
# carried forward by release 9 and refused by release 10 and later (P0522), with nothing written
# to it; then, on a fresh store, 1.3.4 and the group names plan refuses, with the store's
# index unmoved; 1.3.2; what a node of protocol version 13 is sent; a node of version 12, sent
# the route with no groups and not the one with groups, with the server's line and the node
# view's that say so; and version 13 again.
#
# With GROUPS_SSH naming a machine (root or passwordless sudo, Linux with runsc), the script
# builds the Linux binary, copies it and itself to /var/tmp/nextgen-groups there, and runs the
# real steps as root, then the clean-up, which runs pass or fail. A server, an agent, the
# gateway (as nobody, on ports 8443 and 8088, with a test certificate for *.groups.test) and
# the test provider run on that machine, with two workloads of a stock web server whose access
# log names the subject the gateway sent. Route web is narrowed to group family; route other
# is signed-in with no groups. People sign in with curl on loopback: alice in family, bob in
# guests only, carol with no groups claim. When route web's groups change, bob asks every 0.1 s
# from apply's return, and his first 403 must come within 0.5 s, in each of three rounds. It
# reboots nothing, refuses on a machine marked live (/etc/nextgen/live) or where a nextgen
# server or agent runs, and never creates or deletes a
# machine. Its image goes into its own cache; when Docker Hub refuses the pull, or
# GROUPS_IMAGE_MIRROR=1, the same image is copied from mirror.gcr.io. After a pass it removes
# that folder and leaves the link, the cgroup and /run/nextgen as it found them. Without
# GROUPS_SSH it prints SKIP for the real steps.
#
# It needs bash 3.2, python3, and git and go unless NEXTGEN is given and NEXTGEN_R8 is given
# or GROUPS_NO_R8=1; on the machine curl, openssl, setpriv, skopeo and python3. It prints each
# step's result and on any failure prints the step and exits 1. Every server runs with the test
# hooks, and an undeclared read by a controller (C0101) fails the script.
#
# What it relies on from nextgen:
#   - plan's line under a signed-in route with groups "who: signed-in: anyone that identity
#     provider P (H) signs in and lists in one of the groups "a" or "b"; any other signed-in
#     person gets 403, on a page that names no group", and under one with none "who: signed-in:
#     anyone that identity provider P (H) signs in; every signed-in person is admitted, since
#     the route lists no groups";
#   - "error[P0524] NAME.groups: ..." and "error[P0104] NAME.groups[I]: ..." or "NAME.groups: ...";
#   - the fake node's lines "route T/NAME HOST -> W port P, who signed-in, ..." and "    narrowed
#     to N groups: ..."; the server's line "route T/NAME (HOST, who signed-in, narrowed to N
#     groups) on gateway G is not sent to node N and not served there: its agent speaks protocol
#     version V, below 13"; the "not served" line of `node NAME`;
#   - the release 10 server's line "release 10 does not bring this store forward from cluster
#     version 8: the stored declarations of 2 controllers differ from this release's (P0522): sign-in, backups";
#   - the gateway's "loaded:" line and "sign-in refused: T/NAME: in none of the route's groups (SUB)";
#   - the test provider's POST /test/person?sub=S&username=U&groups=G1,G2 (or no-groups=1);
#   - `logs workload NAME --tenant T`, which prints the app's output alone on stdout.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-all}
case $MODE in all | fake | node | node-clean) ;; *)
	echo "usage: scripts/groups.sh [fake]" >&2
	exit 2
	;;
esac
IMAGE=docker.io/nginxinc/nginx-unprivileged:1.30.6-alpine-slim
RD=/var/tmp/nextgen-groups
HTTPS=8443 HTTP=8088
R8_REF=${R8_REF:-f20e0f55f4c6e4a977c5fcf1034ac531146519a4} # the last commit of release 8
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$ROOT/internal/release/release.go") # this tree's release: 9, or a later one that carries release 8's store
say() { printf '%s\n' "$*"; }

if [ "$MODE" = all ]; then
	if [ "${GROUPS_NO_FAKE:-0}" = 1 ]; then
		say "the fake node steps are not run: GROUPS_NO_FAKE=1"
	else
		bash "$0" fake || exit 1
	fi
	if [ -z "${GROUPS_SSH:-}" ]; then
		say ""
		say "SKIP the real steps (1.3.1 and 1.3.3, through a node's gateway): GROUPS_SSH is not set"
		exit 0
	fi
	H=$GROUPS_SSH
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6"
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $(ssh $SSHO "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) say "FAIL: the machine does not answer ssh, or is neither amd64 nor arm64" >&2; exit 1 ;;
	esac
	BINL=${NEXTGEN_LINUX:-$ROOT/bin/nextgen-groups-linux-$ARCH}
	if [ -z "${NEXTGEN_LINUX:-}" ]; then
		(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	fi
	ssh $SSHO "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chmod 755 $RD $RD/bin && \$S chown -R \$(id -u) $RD" &&
		ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		ssh $SSHO "$H" "cat > $RD/groups.sh" <"$ROOT/scripts/groups.sh" || { say "FAIL: copying to the machine" >&2; exit 1; }
	phase() { ssh $SSHO "$H" "$SU \$S env GROUPS_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD GROUPS_IMAGE_MIRROR=${GROUPS_IMAGE_MIRROR:-0} bash $RD/groups.sh $1"; }
	rc=1
	phase node && rc=0
	say ""
	say "== clean-up on the machine"
	phase node-clean
	if [ $rc = 0 ]; then
		ssh $SSHO "$H" "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
		say ""
		say "PASS all steps"
	else
		say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
	fi
	exit $rc
fi

if [ "${MODE#node}" != "$MODE" ]; then
	[ "${GROUPS_INSIDE:-0}" = 1 ] || { say "FAIL: node mode runs on the machine; run scripts/groups.sh with GROUPS_SSH set" >&2; exit 1; }
	[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
	[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc >/dev/null 2>&1 || { say "FAIL: needs Linux, root and runsc" >&2; exit 1; }
fi

# ---- the clean-up phase on the machine --------------------------------------------------
if [ "$MODE" = node-clean ]; then
	WORK=$RD/work
	pkill -TERM -f "^$RD/bin/nextgen " 2>/dev/null
	sleep 1
	pkill -KILL -f "^$RD/bin/nextgen " 2>/dev/null
	"$RD/bin/nextgen" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	rm -rf "$WORK/private"
	. "$WORK/baseline" 2>/dev/null || { say "no baseline was written: nothing more to restore"; exit 0; }
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc /run/nextgen/gateway.sock
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	say "the machine: nextgen0 $(ip link show nextgen0 >/dev/null 2>&1 && echo present || echo absent) (was $LINK0), /run/nextgen $([ -e /run/nextgen ] && echo present || echo absent) (was $RUN0), /sys/fs/cgroup/nextgen $([ -e /sys/fs/cgroup/nextgen ] && echo present || echo absent) (was $CG0), nextgen processes: $(pgrep -c -f "^$RD/bin/nextgen " 2>/dev/null)"
	exit 0
fi

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
if [ "$MODE" = fake ]; then
	WORK=$(mktemp -d "$TMPROOT/groups.XXXXXX")
	NODE=fake-a ZONE=g.example.com PP=${GROUPS_PORT:-19643}
	ISSUER=https://127.0.0.1:$PP
else
	WORK=$RD/work
	mkdir -p "$WORK"
	chmod 755 "$WORK"
	NODE=node-a ZONE=groups.test PP=19443
	ISSUER=https://localhost:$PP
fi
BIN=${NEXTGEN:-$WORK/nextgen}
CLI=$BIN # the binary client commands run: release 8's while the store is release 8's
PRIV=$WORK/private # holds the client secret; never searched, removed at exit
mkdir -p "$PRIV" && chmod 700 "$PRIV"
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens CACHE=$WORK/../images
STEP="" PID="" NPID="" GPID="" PVPID="" PASSED=0 OUT="" CODE=0
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p
	for p in $GPID $NPID $PID $PVPID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.5
	for p in $GPID $NPID $PID $PVPID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	rm -rf "$PRIV"
	[ "$MODE" = fake ] && [ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
TOKEN_owner=""
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$CLI" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
fig() { nx 0 status --field "$1"; say "$OUT"; }
# inlog SECS FILE TEXT: until FILE holds a line with TEXT.
inlog() {
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2")"
		sleep 0.2
	done
}
# waitfor SECS TEXT ARGS...: until nextgen ARGS prints TEXT.
waitfor() {
	local end=$((SECONDS + $1)) text=$2
	shift 2
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && has "$text" && return 0
		[ "$SECONDS" -ge "$end" ] && fail "nextgen $* does not print \"$text\" after $1 s: $OUT"
		sleep 0.5
	done
}
py() { python3 -I "$WORK/groups.py" "$@"; }

# The changesets the steps apply.
cat >"$WORK/groups.py" <<'PY'
import json, sys

cmd, args = sys.argv[1], sys.argv[2:]

def out(changes):
    print(json.dumps({"changes": changes}))

def route(name, host, to, who, gateway, groups=None):
    f = {"host": host, "to": to, "port": 8080, "who": who, "gateway": gateway}
    if groups is not None:
        f["groups"] = groups
    return {"op": "put", "kind": "route", "name": name, "fields": f}

if cmd == "tenant":
    out([{"op": "put", "kind": "tenant", "name": "groups", "fields": {"description": "made by scripts/groups.sh"}}])
elif cmd == "edge":  # edge NODE ADDRESS ZONE: the gateway with its sign-in host, and the domain
    node, addr, zone = args
    out([{"op": "put", "kind": "domain", "name": "groups", "fields": {"domain": zone, "dns": "rfc2136", "credential": "tsig",
          "dns_server": "127.0.0.1:1", "dns_key_name": "k", "directory": "https://127.0.0.1:1/directory"}},
         {"op": "put", "kind": "gateway", "name": "home", "fields": {"node": node, "address": addr, "sign_in_host": "sign-in." + zone}}])
elif cmd == "idp":  # idp ISSUER CA-FILE: the one identity provider
    f = {"issuer": args[0], "client_id": "nextgen-test", "client_secret": "oidc", "ca": open(args[1]).read()}
    out([{"op": "put", "kind": "identity_provider", "name": "home", "fields": f}])
elif cmd == "fakeapps":  # fakeapps ZONE: three workloads, and route old, signed-in with no groups
    zone = args[0]
    w = lambda n: {"op": "put", "kind": "workload", "name": n, "fields": {"image": "docker.io/library/busybox:1.37", "ports": [{"port": 8080}]}}
    out([w("web"), w("other"), w("old"), route("old", "old." + zone, "old", "signed-in", "home")])
elif cmd == "route":  # route NAME ZONE WHO [GROUPS-JSON]: a route NAME.ZONE to workload NAME
    name, zone, who = args[:3]
    out([route(name, name + "." + zone, name, who, "home", json.loads(args[3]) if len(args) > 3 else None)])
elif cmd == "lookalike":  # lookalike ZONE: route web with names that look alike, built here by code point
    zone = args[0]
    gs = ["caf" + chr(0xE9), "cafe" + chr(0x301), "zero" + chr(0x200B) + "width"]
    out([route("web", "web." + zone, "web", "signed-in", "home", gs)])
elif cmd == "case":  # case CASE ZONE: route web with groups that plan refuses
    c, zone = args
    who, gs = "signed-in", ["family"]
    if c == "public":
        who = "public"
    elif c == "comma":
        gs = ["family", "fam,ily"]
    elif c == "empty":
        gs = [""]
    elif c == "twice":
        gs = ["family", "admins", "family"]
    elif c == "space":
        gs = ["family "]
    elif c == "long":
        gs = ["g" * 129]
    elif c == "many":
        gs = ["g%d" % i for i in range(65)]
    elif c == "control":
        gs = ["fam\u0007ily"]
    out([route("web", "web." + zone, "web", who, "home", gs)])
elif cmd == "apps":  # apps ZONE IMAGE CONF: the real steps' two workloads and their routes
    zone, image, conf = args
    def w(n):
        return {"op": "put", "kind": "workload", "name": n, "fields": {"image": image, "ports": [{"port": 8080}], "memory": "128Mi",
                "files": [{"path": "/etc/nginx/conf.d/default.conf", "text": open(conf).read(), "mode": "0440"}]}}
    out([w("web"), w("other"), route("web", "web." + zone, "web", "signed-in", "home", ["family"]),
         route("other", "other." + zone, "other", "signed-in", "home")])
else:
    sys.exit("groups.py: unknown command " + cmd)
PY

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), mode $MODE"
"$BIN" debug protocol --check >/dev/null || fail "the node protocol's schema is not the pinned one"

# start_server BINARY: the server, on the work directory's store (made at the first start).
start_server() {
	rm -f "$D/nextgen.addr" "$D/nextgen.tls-addr"
	if [ "$MODE" = fake ]; then
		NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 NEXTGEN_SIGNIN_REFRESH=3s "$1" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	else
		NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 "$1" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
	fi
	PID=$!
	local i=0
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
		sleep 0.1
	done
	if [ "$MODE" != fake ]; then
		URL="https://$(cat "$D/nextgen.tls-addr")"
		PIN=$("$1" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
	fi
}
stop_server() {
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
# provider_up: the test provider on loopback, with its root in provider-root.pem.
provider_up() {
	printf 'groups-sh-client-secret-%s%s%s' "$RANDOM" "$RANDOM" "$RANDOM" >"$PRIV/client-secret"
	"$BIN" debug oidc-provider --listen "127.0.0.1:$PP" --issuer "$ISSUER" --client-id nextgen-test --client-secret-file "$PRIV/client-secret" \
		--redirect-uri "https://sign-in.$ZONE/.nextgen/sign-in/callback" --ca-out "$WORK/provider-root.pem" >"$WORK/provider.log" 2>&1 &
	PVPID=$!
	local i=0
	until [ -s "$WORK/provider-root.pem" ]; do
		kill -0 "$PVPID" 2>/dev/null || fail "the test provider exited: $(cat "$WORK/provider.log")"
		i=$((i + 1))
		[ $i -gt 100 ] && fail "the test provider wrote no root: $(cat "$WORK/provider.log")"
		sleep 0.1
	done
}
# declare_edge: tenant groups, the gateway and its sign-in host, the domain, and the identity
# provider, recorded by the sign-in controller.
declare_edge() {
	py tenant >"$WORK/tenant.json"
	nx 0 apply -f "$WORK/tenant.json" --tenant root
	printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$WORK/tsig"
	nx 0 secret set tsig --tenant root <"$WORK/tsig"
	py edge "$NODE" "$1" "$ZONE" >"$WORK/edge.json"
	nx 0 apply -f "$WORK/edge.json" --tenant root
	nx 0 secret set oidc --tenant root <"$PRIV/client-secret"
	py idp "$ISSUER" "$WORK/provider-root.pem" >"$WORK/idp.json"
	nx 0 apply -f "$WORK/idp.json" --tenant root
	waitfor 30 "public signing keys" decisions --from 1.0 --kind provider_metadata
}

# ======================================================================================
# The fake node steps.
# ======================================================================================
if [ "$MODE" = fake ]; then
	STEP=setup
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
	[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
	mkdir -p "$D" "$A"
	# fake_up LOG [FLAGS]: the fake node, its output in LOG.
	fake_up() {
		local log=$1
		shift
		NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
			--script "web=listen:8080,other=listen:8080,old=listen:8080" "$@" >>"$log" 2>&1 &
		NPID=$!
	}
	fake_down() {
		kill -TERM "$NPID" 2>/dev/null
		wait "$NPID" 2>/dev/null
		NPID=""
	}

	# A release 8 binary, for the store's first server.
	R8=${NEXTGEN_R8:-}
	if [ -z "$R8" ] && [ "${GROUPS_NO_R8:-0}" != 1 ]; then
		TOP=$(cd "$ROOT/../.." && pwd)
		mkdir -p "$WORK/r8src"
		if (cd "$TOP" && git archive "$R8_REF" experiments/first-build) 2>"$WORK/r8.err" | tar -x -C "$WORK/r8src" 2>>"$WORK/r8.err" &&
			(cd "$WORK/r8src/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-r8" ./cmd/nextgen) >>"$WORK/r8.err" 2>&1; then
			R8=$WORK/nextgen-r8
		else
			say "SKIP the release 8 store: release 8 could not be built from $R8_REF ($(tail -1 "$WORK/r8.err")); set NEXTGEN_R8 to one"
		fi
		rm -rf "$WORK/r8src"
	fi

	provider_up
	if [ -n "$R8" ]; then
		# Release 9 carried this store forward. From release 10 on it is refused: the sign-in
		# controller's declaration changed (plans/first-fifteen-minutes.md, slice 7), and a
		# release does not bring a declaration forward (P0522). The steps after this one run on
		# a fresh store.
		step "R8 A store made by release 8, with a signed-in route, refused by release $RA"
		DMAIN=$D
		D=$WORK/r8
		CLI=$R8
		start_server "$R8"
		declare_edge 192.0.2.10
		py fakeapps "$ZONE" >"$WORK/apps.json"
		nx 0 apply -f "$WORK/apps.json" --tenant groups
		nx 0 status --field cluster_version
		[ "$OUT" = 8 ] || fail "release 8's store has cluster version $OUT, want 8"
		stop_server
		CLI=$BIN
		E0=$("$BIN" log read --dir "$D" | grep -c '"entry":')
		L0=$("$BIN" log read --dir "$D" | grep '"entry":' | tail -1 | shasum -a 256 | cut -c1-16)
		rm -f "$D/nextgen.addr"
		NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >"$WORK/r$RA-on-8.txt" 2>&1 &
		PID=$!
		i=0
		while kill -0 "$PID" 2>/dev/null; do
			i=$((i + 1))
			[ $i -gt 300 ] && fail "release $RA neither served nor exited within 30 s on release 8's store"
			[ -f "$D/nextgen.addr" ] && [ $i -gt 20 ] && fail "release $RA serves release 8's store: $(tail -3 "$WORK/r$RA-on-8.txt")"
			sleep 0.1
		done
		wait "$PID"
		CR=$?
		PID=""
		[ "$CR" != 0 ] || fail "release $RA exited 0 on release 8's store"
		grep -qF "release $RA does not bring this store forward from cluster version 8: the stored declarations of 2 controllers differ from this release's (P0522): sign-in, backups" "$WORK/r$RA-on-8.txt" ||
			fail "release $RA's refusal of release 8's store does not name P0522 and the sign-in controller: $(tail -5 "$WORK/r$RA-on-8.txt")"
		[ "$("$BIN" log read --dir "$D" | grep -c '"entry":')" = "$E0" ] || fail "release $RA's refused start changed the store's entries"
		[ "$("$BIN" log read --dir "$D" | grep '"entry":' | tail -1 | shasum -a 256 | cut -c1-16)" = "$L0" ] || fail "release $RA's refused start changed the store's last entry"
		say "release $RA, started on release 8's store, exits $CR and says:"
		grep -F 'P0522' "$WORK/r$RA-on-8.txt" | sed 's/^/    /'
		say "PASS release 8 store: release $RA refuses it at start with P0522, by name (the sign-in controller's declaration), and writes nothing to it: $E0 entries, the last (sha256 ${L0}…) byte for byte the one before"
		D=$DMAIN
	fi
	start_server "$BIN"
	declare_edge 192.0.2.10
	py fakeapps "$ZONE" >"$WORK/apps.json"
	nx 0 apply -f "$WORK/apps.json" --tenant groups
	fake_up "$WORK/fake.1.log"
	inlog 30 "$WORK/fake.1.log" "sign-in home: host sign-in.$ZONE, provider home"
	inlog 10 "$WORK/fake.1.log" "route groups/old old.$ZONE -> old port 8080, who signed-in"

	step "1.3.4 Groups on a route that is not signed-in, and names the gateway could never match"
	nx 0 status --field last
	B4=$OUT
	n=0
	# refuse CASE CODE FIELD: plan and apply of route web refused with CODE at FIELD.
	refuse() {
		py case "$1" "$ZONE" >"$WORK/case.json"
		nx 2 plan -f "$WORK/case.json" --tenant groups
		need "error[$2] web.$3:" "plan of case $1"
		[ "$1" = public ] && say "plan of groups on a public route:" && say "$OUT" | grep -F "error[" | sed 's/^/    /'
		nx any apply -f "$WORK/case.json" --tenant groups
		[ "$CODE" != 0 ] || fail "apply of case $1 exited 0: $OUT"
		need "error[$2] web.$3:" "apply of case $1"
		n=$((n + 1))
	}
	refuse public P0524 groups
	refuse comma P0104 'groups[1]'
	refuse empty P0104 'groups[0]'
	refuse twice P0104 'groups[2]'
	refuse space P0104 'groups[0]'
	refuse long P0104 groups # the seed's max_len, before the gateway's rule
	refuse many P0104 groups
	refuse control P0104 'groups[0]'
	nx 0 status --field last
	[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT"
	say "PASS 1.3.4 groups on a public route is refused at plan (P0524, and by apply; with it, 7 group names the gateway could never match are refused with P0104: a comma, empty, listed twice, a space at an end, 129 bytes, 65 groups, a control character; the index stays $B4)"

	step "1.3.2 What plan says a route admits"
	py route web "$ZONE" signed-in '["family","admins"]' >"$WORK/web.json"
	nx 0 plan -f "$WORK/web.json" --tenant groups
	need "who: signed-in: anyone that identity provider home (" "plan of route web"
	need 'signs in and lists in one of the groups "family" or "admins"; any other signed-in person gets 403, on a page that names no group' "plan of route web"
	need "a person added to a group at the provider is admitted at their next sign-in" "plan of route web"
	need "speaks node protocol below version 13 and so does not know groups" "plan of route web"
	lacks "every signed-in person is admitted" "plan of route web"
	lacks "does not list the scope groups" "plan of route web"
	say "the plan of route web, narrowed to groups:"
	say "$OUT" | grep -E 'who:|its limits: a person.s groups' | sed 's/^/    /'
	py route other "$ZONE" signed-in >"$WORK/other.json"
	nx 0 plan -f "$WORK/other.json" --tenant groups
	need "who: signed-in: anyone that identity provider home (" "plan of route other"
	need "signs in; every signed-in person is admitted, since the route lists no groups" "plan of route other"
	lacks "lists in" "plan of route other"
	say "the plan of route other, with no groups:"
	say "$OUT" | grep -E 'who:' | sed 's/^/    /'
	# Names that look alike: a composed letter, the same letter and a combining accent, and a
	# zero-width space. Plan shows each as what the gateway compares, every non-ASCII character
	# escaped. Planned, not applied. BS is a backslash, so this file holds no escape of its own.
	py lookalike "$ZONE" >"$WORK/web-unicode.json"
	nx 0 plan -f "$WORK/web-unicode.json" --tenant groups
	BS=$(printf '\134')
	need 'lists in one of the groups "caf'"$BS"'u00e9", "cafe'"$BS"'u0301" or "zero'"$BS"'u200bwidth"; any other' "plan of route web with names that look alike"
	say "the plan of route web with names that look alike:"
	say "$OUT" | grep -E 'who:' | sed 's/^/    /'
	say "PASS 1.3.2 the plan of the route names the groups, and the plan of a signed-in route with none says every signed-in person is admitted (names that look alike are told apart: every non-ASCII character escaped)"
	nx 0 apply -f "$WORK/web.json" --tenant groups
	nx 0 apply -f "$WORK/other.json" --tenant groups

	step "13 A node of protocol version 13 is sent the route with its groups"
	inlog 20 "$WORK/fake.1.log" "route groups/web web.$ZONE -> web port 8080, who signed-in"
	inlog 10 "$WORK/fake.1.log" "route groups/other other.$ZONE -> other port 8080, who signed-in"
	inlog 10 "$WORK/fake.1.log" '    narrowed to 2 groups: one of the groups "family" or "admins"'
	after=$(awk '/route groups\/other /{getline n; print n}' "$WORK/fake.1.log" | tail -1)
	case $after in *narrowed*) fail "route other was sent with groups: $after" ;; esac
	say "fake-a, at protocol version 13, prints:"
	grep -E -A1 'route groups/(web|other) ' "$WORK/fake.1.log" | tail -4 | sed 's/^/    /'
	say "PASS 13: a node of version 13 is sent route web with its two groups and route other with none"

	step "12 A node of protocol version 12 is not sent the route with groups"
	fake_down
	fake_up "$WORK/fake.2.log" --protocol 10-12
	inlog 20 "$WORK/fake.2.log" "route groups/other other.$ZONE -> other port 8080, who signed-in"
	inlog 10 "$WORK/fake.2.log" "route groups/old old.$ZONE -> old port 8080, who signed-in"
	grep -q 'route groups/web ' "$WORK/fake.2.log" && fail "a node of version 12 was sent route web: $(grep -A1 'route groups/web ' "$WORK/fake.2.log")"
	grep -q 'narrowed to' "$WORK/fake.2.log" && fail "a node of version 12 was sent groups"
	W12="route groups/web (web.$ZONE, who signed-in, narrowed to 2 groups) on gateway home is not sent to node $NODE and not served there: its agent speaks protocol version 12, below 13, and would admit every signed-in person"
	inlog 10 "$D.out" "$W12"
	grep -h 'is not sent to node' "$D.out" | grep -qE 'family|admins' && fail "the server's line names a group"
	nx 0 node "$NODE"
	need "not served   route groups/web (web.$ZONE, who signed-in, narrowed to 2 groups)" "node $NODE"
	lacks family "node $NODE"
	say "the server's log, and node $NODE:"
	grep -h -F "$W12" "$D.out" | tail -1 | sed 's/^/    /'
	say "$OUT" | grep -F 'not served' | sed 's/^/    /'
	say "PASS 12: a node of version 12 is sent route other and route old, not route web; the server's log and the node's view say why, with no group named"

	step "13 again: the route is sent once the node speaks version 13"
	fake_down
	fake_up "$WORK/fake.3.log"
	inlog 20 "$WORK/fake.3.log" "route groups/web web.$ZONE -> web port 8080, who signed-in"
	inlog 10 "$WORK/fake.3.log" '    narrowed to 2 groups'
	nx 0 node "$NODE"
	lacks "not served" "node $NODE at version 13"
	say "PASS 13 again: back at version 13 the node is sent route web with its groups, and its view has no route not served"

	nx 0 status --field undeclared_reads
	[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
	fake_down
	PASSED=1
	say ""
	say "PASS the fake node steps"
	exit 0
fi

# ======================================================================================
# The real steps, on the machine as root.
# ======================================================================================
seed_image() {
	local t m
	t=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
	grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$CACHE/index.json" 2>/dev/null && { say "image $IMAGE is in the cache"; return 0; }
	mkdir -p "$CACHE"
	if [ "${GROUPS_IMAGE_MIRROR:-0}" != 1 ]; then
		if skopeo copy "docker://$IMAGE" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
			say "image $IMAGE pulled from Docker Hub into the run's cache"
			return 0
		fi
		say "Docker Hub refused $IMAGE: $(tail -1 "$WORK/pull.out" | cut -c1-160)"
	fi
	m=mirror.gcr.io/${IMAGE#docker.io/}
	skopeo copy "docker://$m" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "copying $m: $(tail -2 "$WORK/pull.out")"
	say "image $IMAGE taken from $m into the run's cache, under Docker Hub's name"
}
# node_up: the agent, then the gateway as nobody.
node_up() {
	NEXTGEN_TOKEN="$(cat "$WORK/token.node")" NEXTGEN_TEST_HOOKS=1 "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" \
		--image-cache "$CACHE" --gateway-user nobody --gateway-test-cert "$WORK/gw.pem" --gateway-test-key "$WORK/gw.key" >>"$A.out" 2>&1 &
	NPID=$!
	local i=0
	until [ -S /run/nextgen/gateway.sock ]; do
		kill -0 "$NPID" 2>/dev/null || fail "the agent exited: $(tail -3 "$A.out")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the agent made no gateway socket: $(tail -3 "$A.out")"
		sleep 0.1
	done
	NEXTGEN_TEST_HOOKS=1 setpriv --reuid 65534 --regid 65534 --clear-groups "$BIN" gateway --test-https $HTTPS --test-http $HTTP >>"$WORK/gw.log" 2>&1 &
	GPID=$!
}
sessions() {
	local end=$((SECONDS + 60))
	until [ "$(fig sessions_open)" = "$1" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "sessions_open is $(fig sessions_open) after 60 s, want $1: $(tail -3 "$A.out")"
		sleep 0.2
	done
}
waitv() { # waitv SECS WORKLOAD FIELD WANT
	local end=$((SECONDS + $1)) got
	while :; do
		nx any view workload "$2" --tenant groups --field "$3"
		got=$OUT
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\": $(nx any view workload "$2" --tenant groups; say "$OUT" | head -12)"
		sleep 0.5
	done
}

# curl, as home-sign-in.sh drives a sign-in: each host's port 443 is the gateway's test port on
# loopback, and the provider is reached at its issuer's name.
CT=()
for h in web.$ZONE other.$ZONE sign-in.$ZONE; do CT+=(--connect-to "$h:443:127.0.0.1:$HTTPS"); done
CT+=(--connect-to "localhost:$PP:127.0.0.1:$PP")
cu() { curl -sS --max-time 10 --cacert "$WORK/roots.pem" "${CT[@]}" "$@"; }
N=0 H=/dev/null B=/dev/null CODE=""
# req CURL-ARGS: one request, redirects not followed; headers in $H, body in $B, status in $CODE.
req() {
	N=$((N + 1))
	H=$WORK/hdr/$N.h B=$WORK/hdr/$N.b
	CODE=$(cu -o "$B" -D "$H" -w '%{http_code}' "$@" 2>>"$WORK/curl.err") || true
}
hdr() { tr -d '\r' <"$H" | awk -v k="$(printf '%s' "$1" | tr 'A-Z' 'a-z'):" 'tolower($1)==k{sub(/^[^:]*: */,""); print}'; }
loc() { hdr location | tail -1; }
setc() { hdr set-cookie | grep "^$1=" | tail -1; }
cookie() { awk -F'\t' -v h="$2" -v n="$3" '($1==h || $1=="#HttpOnly_" h) && $6==n {print $7}' "$1" | tail -1; }
newjar() { J=$WORK/jar.$1; : >"$J"; }
# The four hops of a sign-in.
start() { # start JAR URL: a page load; AUTH is where it is sent
	req -b "$1" -c "$1" -H 'Accept: text/html' "$2"
	AUTH=$(loc)
	[ "$CODE" = 302 ]
}
authz() { req "$1"; CB=$(loc); [ "$CODE" = 302 ]; }                     # at the provider
callback() { req "$1"; DONE=$(loc); [ "$CODE" = 303 ]; }                 # at the sign-in host
finish() { req -b "$1" -c "$1" "$2"; FINAL=$(loc); [ "$CODE" = 303 ]; } # the hand-over at the route's host
# upto JAR URL: a sign-in up to the hand-over, which is left to the caller.
upto() { start "$1" "$2" && authz "$AUTH" && callback "$CB"; }
# person SUB USER QUERY: who the provider signs in next, and their groups.
person() { cu -o /dev/null -X POST "$ISSUER/test/person?sub=$1&username=$2$3" || fail "the test provider took no person"; }
gwlog() { cat "$WORK/gw.log"; }
loads() { grep -c 'loaded:' "$WORK/gw.log"; }
# applog WORKLOAD: the app's output, read through the API.
applog() { NEXTGEN_TOKEN=$TOKEN_owner "$BIN" logs workload "$1" --tenant groups --dir "$D" 2>/dev/null; }
# seen SECS WORKLOAD TEXT: until the app's output holds TEXT.
seen() {
	local end=$((SECONDS + $1))
	until applog "$2" | grep -qF -- "$3"; do
		[ "$SECONDS" -ge "$end" ] && fail "the app $2 printed no \"$3\" in $1 s: $(applog "$2" | tail -3)"
		sleep 0.3
	done
}
# until_code SECS WANT CURL-ARGS: ask until the status is WANT.
until_code() {
	local end=$((SECONDS + $1)) want=$2
	shift 2
	until req "$@" && [ "$CODE" = "$want" ]; do
		[ "$SECONDS" -ge "$end" ] && return 1
		sleep 0.3
	done
}
# no_group FILE WHAT: FILE names none of the groups any person or route of the run has.
no_group() { ! grep -qE 'family|guests|admins' "$1" || fail "$2 names a group: $(grep -E 'family|guests|admins' "$1" | head -3)"; }

if [ "$MODE" = node ]; then
	pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && fail "a nextgen server or agent is running on this machine; another run is in progress"
	LINK0=present RUN0=present CG0=present
	ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
	[ -e /run/nextgen ] || RUN0=absent
	[ -e /sys/fs/cgroup/nextgen ] || CG0=absent
	printf 'LINK0=%s RUN0=%s CG0=%s\n' $LINK0 $RUN0 $CG0 >"$WORK/baseline"
	STEP=setup
	mkdir -p "$WORK/hdr"
	say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
	seed_image
	# The gateway's certificate, as a domain's wildcard would be, from a test root.
	openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/ca.key" 2>/dev/null &&
		openssl req -x509 -new -key "$WORK/ca.key" -subj "/CN=groups.sh test root" -days 2 -out "$WORK/ca.pem" 2>/dev/null &&
		openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/gw.key" 2>/dev/null &&
		openssl req -new -key "$WORK/gw.key" -subj "/CN=*.$ZONE" -out "$WORK/gw.csr" 2>/dev/null &&
		printf 'subjectAltName=DNS:*.%s\n' "$ZONE" >"$WORK/gw.ext" &&
		openssl x509 -req -in "$WORK/gw.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -CAcreateserial -days 2 -extfile "$WORK/gw.ext" -out "$WORK/gw.pem" 2>/dev/null ||
		fail "openssl: the test certificate"
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
	chmod 600 "$WORK/token.node"
	mkdir -p "$D" "$A"
	start_server "$BIN"
	node_up
	sessions 1
	provider_up
	cat "$WORK/ca.pem" "$WORK/provider-root.pem" >"$WORK/roots.pem"
	declare_edge 127.0.0.1
	# The app: a stock web server whose access log names the host, the path and the subject
	# the gateway sent, on its output.
	cat >"$WORK/default.conf" <<'CONF'
log_format groups 'app: $host $request_uri $status subject=$http_x_nextgen_subject';
server {
    listen 8080;
    listen [::]:8080;
    access_log /dev/stdout groups;
    location / {
        default_type text/plain;
        return 200 "served by the app at $host\n";
    }
}
CONF
	py apps "$ZONE" "$IMAGE" "$WORK/default.conf" >"$WORK/apps.json"
	nx 0 apply -f "$WORK/apps.json" --tenant groups
	waitv 180 web outcome.state converged
	waitv 60 other outcome.state converged
	inlog 30 "$WORK/gw.log" "1 of those narrowed to groups"

	step "1.3.1 A person in the route's group is served; one in none gets 403, and the app sees nothing"
	person alice-1 alice "&groups=family"
	newjar alice
	upto "$J" "https://web.$ZONE/?as=alice" && finish "$J" "$DONE" || fail "alice's sign-in at web: status $CODE at $(basename "$H"): $(head -c 300 "$B")"
	until_code 30 200 -b "$J" -c "$J" "https://web.$ZONE/?as=alice" || fail "alice is not served at web: $CODE $(head -c 300 "$B")"
	grep -qF "served by the app at web.$ZONE" "$B" || fail "alice's page is not the app's: $(head -c 300 "$B")"
	seen 10 web "app: web.$ZONE /?as=alice 200 subject=alice-1"
	person bob-2 bob "&groups=guests"
	newjar bob
	upto "$J" "https://web.$ZONE/?as=bob" || fail "bob's sign-in at web before the hand-over: status $CODE: $(head -c 300 "$B")"
	finish "$J" "$DONE"
	[ "$CODE" = 403 ] || fail "bob, in none of web's groups, got $CODE at the hand-over, want 403: $(head -c 300 "$B")"
	cp "$B" "$WORK/page-403"
	grep -qF "admits only people in certain groups" "$B" || fail "the 403 page does not say why: $(cat "$B")"
	no_group "$WORK/page-403" "the 403 page"
	[ -z "$(cookie "$J" "web.$ZONE" __Host-nextgen-sign-in)" ] || fail "bob holds a sign-in cookie for web after the 403"
	req -b "$J" -c "$J" -H 'Accept: text/html' "https://web.$ZONE/?as=bob"
	[ "$CODE" = 302 ] || fail "bob's next page load at web got $CODE, want 302 to the provider"
	say "the 403 page bob is shown:"
	sed 's/^/    /' "$WORK/page-403"
	newjar bob-other
	upto "$J" "https://other.$ZONE/?as=bob" && finish "$J" "$DONE" || fail "bob's sign-in at other: status $CODE: $(head -c 300 "$B")"
	until_code 30 200 -b "$J" -c "$J" "https://other.$ZONE/?as=bob" || fail "bob is not served at other, which has no groups: $CODE"
	seen 10 other "app: other.$ZONE /?as=bob 200 subject=bob-2"
	applog web >"$WORK/web.app"
	grep -q 'subject=bob-2' "$WORK/web.app" && fail "the app behind web saw a request from bob: $(grep 'subject=bob-2' "$WORK/web.app")"
	grep -q 'as=bob' "$WORK/web.app" && fail "the app behind web saw bob's path: $(grep 'as=bob' "$WORK/web.app")"
	say "the app behind web printed these request lines, none of them bob's:"
	grep '^app: ' "$WORK/web.app" | tail -3 | sed 's/^/    /'
	say "PASS 1.3.1 a route with groups: a person in a listed group is served; a person in none gets 403; the app saw no request from the second (alice, in family, served at web; bob, in guests only, 403 at the hand-over with no cookie, the page naming no group, and served at other, which lists no groups; the app behind web has no line of bob's)"
	person carol-3 carol "&no-groups=1"
	newjar carol
	upto "$J" "https://web.$ZONE/?as=carol" || fail "carol's sign-in at web before the hand-over: $CODE"
	finish "$J" "$DONE"
	[ "$CODE" = 403 ] || fail "carol, whose ID token has no groups claim, got $CODE at web, want 403"
	applog web | grep -q 'subject=carol-3' && fail "the app behind web saw carol"
	say "PASS no claim: carol, whose ID token has no groups claim, is in no group: 403 at web, and the app saw nothing"

	step "1.3.3 A group added at the provider admits at the next sign-in"
	person bob-2 bob "&groups=guests,family"
	J=$WORK/jar.bob
	upto "$J" "https://web.$ZONE/?as=bob-again" && finish "$J" "$DONE" || fail "bob's next sign-in at web: status $CODE: $(head -c 300 "$B")"
	until_code 30 200 -b "$J" -c "$J" "https://web.$ZONE/?as=bob-again" || fail "bob, now in family, is not served at web: $CODE $(head -c 300 "$B")"
	seen 10 web "app: web.$ZONE /?as=bob-again 200 subject=bob-2"
	R=$(grep -c "sign-in refused: groups/web: in none of the route's groups (bob-2)" "$WORK/gw.log")
	[ "$R" -ge 1 ] || fail "the gateway's log has no refusal of bob at route groups/web: $(grep 'sign-in refused' "$WORK/gw.log" | tail -3)"
	no_group "$WORK/gw.log" "the gateway's log"
	grep -q 'guests' "$A.out" && fail "the agent's log names a group of bob's"
	say "the gateway's lines for the refusals:"
	grep -F "sign-in refused: groups/web: in none of the route's groups" "$WORK/gw.log" | sed 's/^/    /'
	say "PASS 1.3.3 a group added at the provider admits the person at their next sign-in, and the gateway's log names the route and no group of the person's (bob, given family beside guests, is served at web at his next page load; each refusal line of bob's ($R) names groups/web and bob-2, and the log names no group anywhere)"

	step "Removal: at the provider at the next sign-in, at the route within 0.5 s"
	person bob-2 bob "&groups=guests"
	req -b "$J" -c "$J" "https://web.$ZONE/?as=bob-kept"
	[ "$CODE" = 200 ] || fail "bob's sign-in from before his removal at the provider got $CODE, want 200 (kept until it ends)"
	py route web "$ZONE" signed-in '["admins"]' >"$WORK/web-admins.json"
	py route web "$ZONE" signed-in '["family"]' >"$WORK/web-family.json"
	# narrow R: route web's groups become admins, and from apply's return bob asks every 0.1 s,
	# each request with a path of its own, until his first 403. The control plane sends a route's
	# change at once (the change feed kicks the sessions), so the bound is 0.5 s. A change that
	# is not kicked waits for the next keepalive (every 5 s) or for some other change that kicks
	# the sessions; on this node that came about 1 s after each apply. Adds the round's figures
	# to TIMES.
	narrow() {
		local L0 T0 MS SERVED REACHED k=0 r=$1
		L0=$(loads)
		nx 0 apply -f "$WORK/web-admins.json" --tenant groups
		T0=$(date +%s%N)
		while :; do
			k=$((k + 1))
			req -b "$J" -c "$J" "https://web.$ZONE/?as=bob-cut-$r-$k"
			MS=$((($(date +%s%N) - T0) / 1000000))
			[ "$CODE" = 403 ] && break
			[ "$CODE" = 200 ] || fail "round $r: bob's request $k at web, $MS ms after apply returned, got $CODE, want 200 or 403: $(head -c 300 "$B")"
			[ "$MS" -ge 7000 ] && fail "round $r: bob is still served at web $MS ms after route web's groups became admins ($k requests)"
			sleep 0.1
		done
		SERVED=$((k - 1))
		[ "$MS" -lt 500 ] || fail "round $r: bob's first 403 at web came $MS ms after apply returned, want under 500 ms ($SERVED requests served before it)"
		[ "$(loads)" -gt "$L0" ] || fail "round $r: bob got 403 but the gateway logged no new load"
		sleep 1 # the app's last lines reach its log
		applog web >"$WORK/web.app.cut"
		REACHED=$(grep -c "as=bob-cut-$r-" "$WORK/web.app.cut")
		[ "$REACHED" = "$SERVED" ] || fail "round $r: the gateway served bob $SERVED times before the 403 and the app logged $REACHED of his requests"
		grep -q "as=bob-cut-$r-$k " "$WORK/web.app.cut" && fail "round $r: the app behind web saw bob's request that got 403"
		[ -z "$(cookie "$J" "web.$ZONE" __Host-nextgen-sign-in)" ] || fail "round $r: bob still holds his sign-in cookie for web after the 403"
		TIMES="$TIMES${TIMES:+, }$MS ms with $SERVED served"
	}
	# readmit R: route web is narrowed to family again, and bob, given family at the provider,
	# signs in afresh and is served.
	readmit() {
		local end=$((SECONDS + 15))
		nx 0 apply -f "$WORK/web-family.json" --tenant groups
		person bob-2 bob "&groups=family"
		newjar "bob-$1"
		until upto "$J" "https://web.$ZONE/?as=bob-back-$1" && finish "$J" "$DONE" && req -b "$J" -c "$J" "https://web.$ZONE/?as=bob-back-$1" && [ "$CODE" = 200 ]; do
			[ "$SECONDS" -ge "$end" ] && fail "round $1: bob, given family again, is not served at web after 15 s: $CODE"
			newjar "bob-$1"
			sleep 0.3
		done
	}
	TIMES=""
	narrow 1
	req -b "$J" -c "$J" -H 'Accept: text/html' "https://web.$ZONE/?as=bob-afresh"
	[ "$CODE" = 302 ] || fail "bob's page load after the 403 got $CODE, want 302: a sign-in afresh"
	applog web | grep -q 'as=bob-afresh' && fail "the app behind web saw bob's page load after the 403"
	readmit 2
	narrow 2
	readmit 3
	narrow 3
	no_group "$WORK/gw.log" "the gateway's log"
	say "PASS removal: taken out of family at the provider, bob keeps web while his sign-in lasts (200); with web's groups changed to admins, his first 403 came $TIMES after apply returned, in three rounds (bound 500 ms each, asking every 0.1 s); the app logged exactly the requests served, his cookie is cleared so the next page load signs in afresh, and the app sees nothing after the 403"

	nx 0 status --field undeclared_reads
	[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
	PASSED=1
	say ""
	say "PASS the real steps"
	exit 0
fi
