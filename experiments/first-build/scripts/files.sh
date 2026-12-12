#!/usr/bin/env bash
# files.sh: files in a workload (plans/home-cluster.md, 1.2, and "Build log: 1.2"). A
# workload's files field lists files, as text or base64, that the node writes for each
# instance into a directory of the execution only root can reach, and binds read-only at
# their paths (release 8, node protocol version 12). Plan prints each file's path, size and
# SHA-256 and refuses what the node would refuse; R0114 says when a node could not deliver one.
#
#   scripts/files.sh                                   # fake node steps; real steps if FILES_SSH is set
#   . ../local.env; FILES_SSH=$MICROVM_SSH scripts/files.sh
#
# The fake node steps run on this machine with `nextgen fake run`: plan's lines for the example
# of examples/home4 and the digests the fake node is sent, a change of one file and `get --at`,
# a held workload and a job, an agent of protocol version 11, each refusal of 1.2.4 with the
# store's index unmoved, the bytes a placement of the example adds to the log (1.2.9), and six
# workloads at the cap on one node, where the sixth loses its files to the frame (R0115).
#
# With FILES_SSH naming a machine (root or passwordless sudo, Linux with runsc, that may be
# rebooted once), the script builds the Linux binary, copies it, itself and examples/home4 to
# /var/tmp/nextgen-files there, and runs the real steps as root in three phases: before the
# reboot, after it, and the clean-up, which runs pass or fail. A server, an agent and the
# gateway run on that machine; the gateway runs as nobody on ports 8443 and 8088 with a test
# certificate for *.files.test, and every file is fetched through it on loopback. The machine
# is rebooted once, for 1.2.6, and for nothing else. It refuses on a machine marked live
# (/etc/nextgen/live) or where a nextgen server or agent runs, and never creates or deletes a
# machine. Its image goes into its own cache; when Docker Hub refuses the pull, or
# FILES_IMAGE_MIRROR=1, the same image is copied from mirror.gcr.io. After a pass it removes
# that folder and leaves the link, the cgroup and /run/nextgen as it found them. Without
# FILES_SSH it prints SKIP for the real steps. 1.2.10, the raise on the standing install, is
# not here: the supervisor runs it.
#
# It needs bash 3.2, python3, and on the machine curl, openssl, setpriv and skopeo; it prints
# each step's result and on any failure prints the step and exits 1. Every server runs with
# the test hooks, and an undeclared read by a controller (C0101) fails the script.
#
# What it relies on from nextgen:
#   - plan's lines under a workload: "files: N, B bytes in all of a cap of 524288 (512 KiB)...",
#     "file PATH: B bytes, sha256 H, mode M, owner O", and for a changed file "file PATH:
#     changed, B -> B2 bytes, sha256 H -> H2"; the field's own line shows no content;
#   - each refusal "error[P0104] NAME.files[I].FIELD ..." or "error[P0104] NAME.files ...";
#   - plan's "frame: ..." line under a workload and "warning[R0115]: ..."; the server's line
#     "the declared files of NAME/0 were not sent";
#   - the fake node's line "file NAME/0 generation G: PATH B bytes sha256 H mode M user U" and
#     "secret NAME/0 generation G: declared-files version 0: not sent: ...";
#   - `view workload NAME --field` instance.generation, instance.state, instance.id,
#     instance.address, outcome.state, diagnosis.code, diagnosis.line, ready;
#   - `get workload NAME --at INDEX --field files`; `log read --dir D`, each entry's "bytes" and
#     its rows' names ("NAME/0.G" for a placement); `status --field last`.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-all}
case $MODE in all | fake | node-before | node-after | node-clean) ;; *)
	echo "usage: scripts/files.sh [fake]" >&2
	exit 2
	;;
esac
IMAGE=docker.io/nginxinc/nginx-unprivileged:1.30.6-alpine-slim
ZONE=files.test
RD=/var/tmp/nextgen-files
HTTPS=8443 HTTP=8088
say() { printf '%s\n' "$*"; }

if [ "$MODE" = all ]; then
	bash "$0" fake || exit 1
	if [ -z "${FILES_SSH:-}" ]; then
		say ""
		say "SKIP the real steps (1.2.1 to 1.2.3, 1.2.5 to 1.2.8 on a node, the kept folder): FILES_SSH is not set"
		say "1.2.10 is not in this script: the release raised on the standing install is the supervisor's"
		exit 0
	fi
	H=$FILES_SSH
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6"
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $(ssh $SSHO "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) say "FAIL: the machine does not answer ssh, or is neither amd64 nor arm64" >&2; exit 1 ;;
	esac
	BINL=$ROOT/bin/nextgen-files-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	(cd "$ROOT" && python3 -I examples/home4/make.py) || { say "FAIL: examples/home4/make.py" >&2; exit 1; }
	ssh $SSHO "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chmod 755 $RD $RD/bin && \$S chown -R \$(id -u) $RD" &&
		ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		ssh $SSHO "$H" "cat > $RD/files.sh" <"$ROOT/scripts/files.sh" &&
		ssh $SSHO "$H" "cat > $RD/web.json" <"$ROOT/examples/home4/web.json" &&
		ssh $SSHO "$H" "cat > $RD/logo.png" <"$ROOT/examples/home4/site/logo.png" || { say "FAIL: copying to the machine" >&2; exit 1; }
	phase() { ssh $SSHO "$H" "$SU \$S env FILES_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD FILES_IMAGE_MIRROR=${FILES_IMAGE_MIRROR:-0} bash $RD/files.sh $1"; }
	rc=1
	if phase node-before; then
		say ""
		say "== the reboot, for 1.2.6 (the only reboot this script asks for)"
		ssh $SSHO "$H" "$SU \$S systemctl reboot" >/dev/null 2>&1
		t0=$SECONDS up=0
		for _ in $(seq 60); do
			sleep 5
			ssh $SSHO "$H" "cmp -s /proc/sys/kernel/random/boot_id $RD/work/boot_id || echo new" 2>/dev/null | grep -q new && { up=1; break; }
		done
		if [ "$up" = 1 ]; then
			say "   back with a new boot ID $((SECONDS - t0)) s after the reboot was asked for"
			phase node-after && rc=0
		else
			say "FAIL: the machine did not come back with a new boot in 300 s" >&2
		fi
	fi
	say ""
	say "== clean-up on the machine"
	phase node-clean
	if [ $rc = 0 ]; then
		ssh $SSHO "$H" "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
		say ""
		say "PASS all steps; 1.2.10 is the supervisor's, on the standing install"
	else
		say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
	fi
	exit $rc
fi

if [ "${MODE#node-}" != "$MODE" ]; then
	[ "${FILES_INSIDE:-0}" = 1 ] || { say "FAIL: node mode runs on the machine; run scripts/files.sh with FILES_SSH set" >&2; exit 1; }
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
	. "$WORK/baseline" 2>/dev/null || { say "no baseline was written: nothing more to restore"; exit 0; }
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc /run/nextgen/gateway.sock
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	[ -e /run/nextgen-files-probe ] && rm -rf /run/nextgen-files-probe && say "removed /run/nextgen-files-probe, which the run should never have made"
	say "the machine: nextgen0 $(ip link show nextgen0 >/dev/null 2>&1 && echo present || echo absent) (was $LINK0), /run/nextgen $([ -e /run/nextgen ] && echo present || echo absent) (was $RUN0), /sys/fs/cgroup/nextgen $([ -e /sys/fs/cgroup/nextgen ] && echo present || echo absent) (was $CG0), nextgen processes: $(pgrep -c -f "^$RD/bin/nextgen " 2>/dev/null)"
	exit 0
fi

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
if [ "$MODE" = fake ]; then
	WORK=$(mktemp -d "$TMPROOT/files.XXXXXX")
	NODE=fake-a SCALE=10
else
	WORK=$RD/work
	mkdir -p "$WORK"
	chmod 755 "$WORK"
	NODE=node-a SCALE=1
fi
BIN=${NEXTGEN:-$WORK/nextgen}
EX=${FILES_EXAMPLE:-$ROOT/examples/home4/web.json}
LOGO=$ROOT/examples/home4/site/logo.png
if [ "$MODE" != fake ]; then EX=$RD/web.json LOGO=$RD/logo.png; fi
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens CACHE=$WORK/../images
STEP="" PID="" NPID="" GPID="" PASSED=0 OUT="" CODE=0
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
	for p in $GPID $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.5
	for p in $GPID $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$MODE" = fake ] && [ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
TOKEN_owner=$(cat "$WORK/token.owner" 2>/dev/null)
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
vf() { nx 0 view workload "$1" --tenant files --field "$2"; say "$OUT"; }
fig() { nx 0 status --field "$1"; say "$OUT"; }
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\": $(nx any view workload "$2" --tenant files; say "$OUT" | head -12)"
		sleep 0.3
	done
}
# inlog SECS FILE TEXT: until FILE holds a line with TEXT.
inlog() {
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2")"
		sleep 0.2
	done
}
sha256f() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -c1-64; else shasum -a 256 "$1" | cut -c1-64; fi
}
apply_ok() { # apply_ok FILE: apply in tenant files; the commit's index in IDX
	nx 0 apply -f "$1" --tenant files
	need committed "apply $(basename "$1")"
	IDX=$(say "$OUT" | sed -n 's/^committed at index \([0-9.]*\).*/\1/p' | head -1)
}

# The example's helpers, in python: the changesets the steps apply, and the digests they expect.
cat >"$WORK/files.py" <<'PY'
import base64, hashlib, json, sys

def load(p):
    with open(p) as f:
        return json.load(f)

def content(f):
    return f["text"].encode() if "text" in f else base64.b64decode(f["base64"])

def lines(files):
    for f in files:
        b = content(f)
        print(f["path"], len(b), hashlib.sha256(b).hexdigest())

cmd, args = sys.argv[1], sys.argv[2:]
if cmd == "expect":  # expect EXAMPLE: PATH BYTES SHA256 for each declared file
    lines(load(args[0])["changes"][0]["fields"]["files"])
elif cmd == "files-at":  # files-at: the same from `get --field files` on stdin
    lines(json.load(sys.stdin))
elif cmd == "total":
    print(sum(len(content(f)) for f in load(args[0])["changes"][0]["fields"]["files"]))
elif cmd == "web":  # web EXAMPLE ZONE|- [hold=H] [index=TEXT] [nolisten] [name=N]: a changeset
    d = load(args[0])
    zone = args[1]
    w = d["changes"][0]
    opts = dict(a.split("=", 1) if "=" in a else (a, "") for a in args[2:])
    if "name" in opts:
        w["name"] = opts["name"]
    if "hold" in opts:
        w["fields"]["hold"] = opts["hold"]
    for f in w["fields"]["files"]:
        if f["path"].endswith("/index.html") and "index" in opts:
            f["text"] = f["text"].replace("<h1>Home</h1>", "<h1>" + opts["index"] + "</h1>")
        if f["path"].endswith("default.conf") and "nolisten" in opts:
            f["text"] = "".join(l for l in f["text"].splitlines(True) if "listen [::]" not in l)
    if "nofiles" in opts:
        del w["fields"]["files"]
    if zone == "-":
        d["changes"] = [w]
    else:
        r = d["changes"][1]
        r["fields"]["host"] = r["fields"]["host"].replace("ZONE", zone)
        r["fields"]["gateway"] = "home"
    print(json.dumps(d))
elif cmd == "refusal":  # refusal CASE: one workload whose files plan refuses
    case = args[0]
    img = "docker.io/library/busybox:1.37"
    files = [{"path": "/etc/app.conf", "text": "x"}]
    fields = {"image": img}
    big = "y" * 300000
    if case == "relative":
        files = [{"path": "etc/app.conf", "text": "x"}]
    elif case == "dotdot":
        files = [{"path": "/srv/../etc/app.conf", "text": "x"}]
    elif case == "twice":
        files = [{"path": "/etc/app.conf", "text": "x"}, {"path": "/etc/app.conf", "text": "y"}]
    elif case == "secret":
        files = [{"path": "/run/secrets/pw", "text": "x"}]
    elif case == "hosts":
        files = [{"path": "/etc/hosts", "text": "x"}]
    elif case == "mount":
        files = [{"path": "/data", "text": "x"}]
        fields["mounts"] = [{"volume": "data", "path": "/data"}]
    elif case == "beneath":
        files = [{"path": "/data/app.conf", "text": "x"}]
        fields["mounts"] = [{"volume": "data", "path": "/data"}]
    elif case == "both":
        files = [{"path": "/etc/app.conf", "text": "x", "base64": "eA=="}]
    elif case == "neither":
        files = [{"path": "/etc/app.conf"}]
    elif case == "badb64":
        files = [{"path": "/etc/app.conf", "base64": "not base64!"}]
    elif case == "count":
        files = [{"path": "/etc/f%d" % i, "text": "x"} for i in range(65)]
    elif case == "bytes":
        files = [{"path": "/etc/a", "text": big}, {"path": "/etc/b", "text": big}]
    elif case == "mode":
        files = [{"path": "/etc/app.conf", "text": "x", "mode": "0644"}]
    elif case == "user2g":
        files = [{"path": "/etc/app.conf", "text": "x", "user": 2147483648}]
    fields["files"] = files
    print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": "bad", "fields": fields}]}))
elif cmd == "cap":  # cap NAME: a workload with one file of 512 KiB, the cap, as base64 of
    # bytes that do not compress (a SHA-256 chain from the name)
    out, h = bytearray(), args[0].encode()
    while len(out) < 524288:
        h = hashlib.sha256(h).digest()
        out += h
    f = {"path": "/etc/cap.bin", "base64": base64.b64encode(bytes(out[:524288])).decode()}
    print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": args[0],
                                   "fields": {"image": "docker.io/library/busybox:1.37", "files": [f]}}]}))
elif cmd == "entries":  # entries NAME...: from `log read` on stdin, the bytes of the entries
    # that write NAME's first placement (NAME/0.1), and of NAME's own puts, by kind of entry
    want = set(args)
    for l in sys.stdin:
        d = json.loads(l)
        e = d.get("entry")
        if not e:
            continue
        for r in e.get("rows", []):
            n = r.get("n", "")
            base = n.split("/")[0]
            if base in want and n == base + "/0.1":
                print("placement", base, d["bytes"])
            elif base in want and n == base and e.get("type") == "changeset":
                print("put", base, d["bytes"], r.get("op"))
PY
py() { python3 -I "$WORK/files.py" "$@"; }

# expect_plan FILE...: each declared file's line in OUT, with the digest computed here.
expect_plan() {
	local p n h
	while read -r p n h; do
		need "file $p: $n bytes, sha256 $h" "plan of the example"
	done <"$WORK/expect"
}

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), mode $MODE"
py expect "$EX" >"$WORK/expect"
[ "$(wc -l <"$WORK/expect" | tr -d ' ')" = 7 ] || fail "the example declares $(wc -l <"$WORK/expect") files, want 7 (the config and a site of six)"
TOTAL=$(py total "$EX")

# start_server: the server, on the work directory's store (made at the first start).
start_server() {
	rm -f "$D/nextgen.addr" "$D/nextgen.tls-addr"
	if [ "$MODE" = fake ]; then
		NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
	else
		NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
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
		PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
	fi
}
# node_up [FLAGS]: the fake node, or the agent and then the gateway as nobody.
node_up() {
	if [ "$MODE" = fake ]; then
		NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
			--script "web=listen:8080,bare=listen:8080,once=exit:0" --time-scale "$SCALE" "$@" >>"$A.out" 2>&1 &
		NPID=$!
		return
	fi
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" \
		--image-cache "$CACHE" --gateway-user nobody --gateway-test-cert "$WORK/gw.pem" --gateway-test-key "$WORK/gw.key" >>"$A.out" 2>&1 &
	NPID=$!
	local i=0
	until [ -S /run/nextgen/gateway.sock ]; do
		kill -0 "$NPID" 2>/dev/null || fail "the agent exited: $(tail -3 "$A.out")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the agent made no gateway socket: $(tail -3 "$A.out")"
		sleep 0.1
	done
	[ -n "$GPID" ] && return
	NEXTGEN_TEST_HOOKS=1 setpriv --reuid 65534 --regid 65534 --clear-groups "$BIN" gateway --test-https $HTTPS --test-http $HTTP >>"$WORK/gw.log" 2>&1 &
	GPID=$!
}
node_down() {
	kill -TERM "$NPID" 2>/dev/null
	wait "$NPID" 2>/dev/null
	NPID=""
}
sessions() {
	local end=$((SECONDS + 60))
	until [ "$(fig sessions_open)" = "$1" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "sessions_open is $(fig sessions_open) after 60 s, want $1: $(tail -3 "$A.out")"
		sleep 0.2
	done
}
# fetch PATH OUTFILE: GET https://web.files.test:8443/PATH through the gateway, on loopback.
fetch() {
	curl -sS --max-time 10 --cacert "$WORK/ca.pem" --resolve "web.$ZONE:$HTTPS:127.0.0.1" -o "$2" -w '%{http_code}' "https://web.$ZONE:$HTTPS/$1" 2>>"$WORK/curl.err"
}
# served SECS: until every site file fetched through the gateway has the digest expected now
# (in $WORK/expect); the page's body in $WORK/got/index.html.
served() {
	local end=$((SECONDS + $1)) p n h ok code
	mkdir -p "$WORK/got"
	while :; do
		ok=1
		while read -r p n h; do
			case $p in /usr/share/nginx/html/*) ;; *) continue ;; esac
			code=$(fetch "${p#/usr/share/nginx/html/}" "$WORK/got/${p##*/}")
			[ "$code" = 200 ] && [ "$(sha256f "$WORK/got/${p##*/}")" = "$h" ] || { ok=0; break; }
		done <"$WORK/expect"
		[ $ok = 1 ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "the gateway did not serve $p with sha256 $h in $1 s (HTTP $code; got $(sha256f "$WORK/got/${p##*/}" 2>/dev/null)): $(tail -2 "$WORK/curl.err") $(tail -2 "$WORK/gw.log")"
		sleep 0.5
	done
}
eid() { printf '%s-%010d' "$(vf web instance.id)" "$(vf web instance.generation)"; }
rx() { runsc --root /run/nextgen/runsc exec "$@"; }
seed_image() {
	local t m
	t=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
	grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$CACHE/index.json" 2>/dev/null && { say "image $IMAGE is in the cache"; return 0; }
	mkdir -p "$CACHE"
	if [ "${FILES_IMAGE_MIRROR:-0}" != 1 ]; then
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

# ======================================================================================
# The fake node steps.
# ======================================================================================
if [ "$MODE" = fake ]; then
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
	[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
	mkdir -p "$D" "$A"
	STEP=setup
	start_server
	node_up
	printf '{"changes":[{"op":"put","kind":"tenant","name":"files","fields":{"description":"made by scripts/files.sh"}}]}' >"$WORK/tenant.json"
	nx 0 apply -f "$WORK/tenant.json" --tenant root

	step "1.2.1, on a fake node: plan's lines for the example, and what the node is sent"
	py web "$EX" - >"$WORK/web.json"
	nx 0 plan -f "$WORK/web.json" --tenant files
	expect_plan
	need "files: 7, $TOTAL bytes in all of a cap of 524288 (512 KiB)" "plan of the example"
	need 'files (field 17) = "7 files, '"$TOTAL"' bytes (listed above)"' "the field's line"
	has "A page served from files" && fail "plan printed a file's content: $OUT"
	say "$OUT" | grep -E '^    (files|file /)' | cut -c1-150 | sed 's/^/   /'
	apply_ok "$WORK/web.json"
	I1=$IDX
	waitv 60 web outcome.state converged
	while read -r p n h; do inlog 20 "$A.out" "file web/0 generation 1: $p $n bytes sha256 $h"; done <"$WORK/expect"
	say "ok 1.2.1 (fake node): plan prints the seven paths (the config and the site's six) with sizes and digests and the total of $TOTAL bytes against the cap of 524288; the node is sent each file with the digest plan printed; plan prints no content"

	step "1.2.2, on a fake node: one file changed, and get --at the earlier index"
	cp "$WORK/expect" "$WORK/expect.1"
	py web "$EX" - index="Home, changed" >"$WORK/web2.json"
	nx 0 plan -f "$WORK/web2.json" --tenant files
	OLD=$(grep '/index.html ' "$WORK/expect.1" | cut -d' ' -f3)
	NEW=$(py web "$EX" - index="Home, changed" >"$WORK/web2.tmp" && python3 -I -c 'import json,sys,hashlib; f=[f for f in json.load(open(sys.argv[1]))["changes"][0]["fields"]["files"] if f["path"].endswith("/index.html")][0]; print(hashlib.sha256(f["text"].encode()).hexdigest())' "$WORK/web2.tmp")
	need "sha256 $OLD -> $NEW" "the plan of a changed file"
	need "restart: a restart at a new placement generation" "the plan of a changed file"
	need "file /usr/share/nginx/html/about.html: unchanged" "the plan of a changed file"
	say "$OUT" | grep -E 'index.html|files \(field' | cut -c1-200 | sed 's/^/   /'
	apply_ok "$WORK/web2.json"
	waitv 60 web instance.generation 2
	inlog 20 "$A.out" "file web/0 generation 2: /usr/share/nginx/html/index.html"
	grep -q "file web/0 generation 2: /usr/share/nginx/html/index.html [0-9]* bytes sha256 $NEW" "$A.out" || fail "generation 2 was not sent the new index.html: $(grep 'generation 2: .*index.html' "$A.out")"
	nx 0 get workload web --tenant files --at "$I1" --field files
	say "$OUT" | py files-at >"$WORK/at.1"
	grep -q "/usr/share/nginx/html/index.html [0-9]* $OLD\$" "$WORK/at.1" || fail "get --at $I1 shows index.html as $(grep index.html "$WORK/at.1"), want sha256 $OLD"
	say "ok 1.2.2 (fake node): plan says the workload restarts and shows sha256 ${OLD:0:12}... -> ${NEW:0:12}...; generation 2 is sent the new bytes; get --at $I1 shows the old digest"

	step "Held (release 7): a held workload's files change nothing until the lift"
	py web "$EX" - index="Home, changed" hold=recovering >"$WORK/held.json"
	apply_ok "$WORK/held.json"
	waitv 60 web instance.state held
	G=$(vf web instance.generation)
	L0=$(wc -l <"$A.out")
	py web "$EX" - index="Home, held" hold=recovering >"$WORK/held2.json"
	nx 0 plan -f "$WORK/held2.json" --tenant files
	need "changed, " "the plan of a file changed while held"
	apply_ok "$WORK/held2.json"
	sleep 2
	[ "$(vf web instance.state)" = held ] || fail "web is not held after its file changed: $(vf web instance.state)"
	tail -n +$((L0 + 1)) "$A.out" | grep -q '^file web/0 ' && fail "the node was sent web's files while held: $(tail -n +$((L0 + 1)) "$A.out" | grep '^file web/0 ' | head -2)"
	py web "$EX" - index="Home, held" hold=none >"$WORK/lift.json"
	H2=$(python3 -I -c 'import json,sys,hashlib; f=[f for f in json.load(open(sys.argv[1]))["changes"][0]["fields"]["files"] if f["path"].endswith("/index.html")][0]; print(hashlib.sha256(f["text"].encode()).hexdigest())' "$WORK/lift.json")
	apply_ok "$WORK/lift.json"
	waitv 60 web outcome.state converged
	G2=$(vf web instance.generation)
	grep -q "file web/0 generation $G2: /usr/share/nginx/html/index.html [0-9]* bytes sha256 $H2" "$A.out" || fail "after the lift, generation $G2 was not sent the file declared while held: $(grep "generation $G2: .*index.html" "$A.out")"
	say "PASS held: while held (generation $G), a changed file sends nothing to the node; at the lift, generation $G2 starts with the file declared while held"

	step "A job gets its files like a service"
	printf '{"changes":[{"op":"put","kind":"workload","name":"once","fields":{"image":"docker.io/library/busybox:1.37","user":"1000","lifecycle":"job","files":[{"path":"/etc/once.conf","text":"run once\\n","mode":"0400"}]}}]}' >"$WORK/once.json"
	apply_ok "$WORK/once.json"
	inlog 30 "$A.out" "file once/0 generation 1: /etc/once.conf 9 bytes sha256 "
	waitv 60 once instance.state done
	say "PASS job: the job once is sent its file (/etc/once.conf, 9 bytes, mode 0400) and is done after its exit 0"

	step "An agent of protocol version 11 is sent no file: the instance is refused, not started without them"
	node_down
	sessions 0
	L0=$(wc -l <"$A.out")
	node_up --protocol 10-11
	sessions 1
	inlog 30 "$A.out" "declared-files version 0: not sent: the instance's 7 declared files were not sent: the node's agent speaks protocol version 11, below 12"
	tail -n +$((L0 + 1)) "$A.out" | grep -q '^file web/0 ' && fail "a version-11 agent was sent files: $(tail -n +$((L0 + 1)) "$A.out" | grep '^file ' | head -2)"
	tail -n +$((L0 + 1)) "$A.out" | grep 'declared-files' | head -1 | cut -c1-240 | sed 's/^/   /'
	node_down
	sessions 0
	node_up
	sessions 1
	say "PASS old agent: a session of version 11 is sent no file, and in their place a secret delivery whose error every agent since version 7 refuses to start with (R0109 on a real agent; the fake node does not refuse it)"

	step "1.2.4 Each refusal at plan, with its field named; the store's index does not move"
	nx 0 status --field last
	B4=$OUT
	for c in relative:files[0].path dotdot:files[0].path twice:files[1].path secret:files[0].path hosts:files[0].path \
		mount:files[0].path beneath:files[0].path both:files[0].text neither:files[0].text badb64:files[0].base64 \
		count:files bytes:files mode:files[0].mode user2g:files[0].user; do
		py refusal "${c%%:*}" >"$WORK/bad.json"
		nx 2 plan -f "$WORK/bad.json" --tenant files
		need "error[P0104] bad.${c#*:}" "the plan of refusal ${c%%:*}"
		say "   ${c%%:*}: $(say "$OUT" | grep -F "error[P0104] bad.${c#*:}" | head -1 | cut -c1-170)"
		nx 2 apply -f "$WORK/bad.json" --tenant files
		need "error[P0104] bad.${c#*:}" "the apply of refusal ${c%%:*}"
	done
	nx 0 status --field last
	[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT across the refusals"
	nx 1 get workload bad --tenant files
	say "PASS 1.2.4 each refusal is refused at plan with its field named, and the store's index does not move (14 refusals, each planned and applied; the index stays $B4)"

	step "1.2.9 The bytes one placement of the example adds to the log"
	py web "$EX" - name=bare nofiles >"$WORK/bare.json"
	apply_ok "$WORK/bare.json"
	waitv 60 bare outcome.state converged
	"$BIN" log read --dir "$D" --from 1 2>/dev/null | py entries web bare >"$WORK/entries"
	PW=$(sed -n 's/^placement web \([0-9]*\)$/\1/p' "$WORK/entries" | head -1)
	PB=$(sed -n 's/^placement bare \([0-9]*\)$/\1/p' "$WORK/entries" | head -1)
	UW=$(sed -n 's/^put web \([0-9]*\) insert$/\1/p' "$WORK/entries" | head -1)
	CW=$(sed -n 's/^put web \([0-9]*\) update$/\1/p' "$WORK/entries" | head -1)
	[ -n "$PW" ] && [ -n "$PB" ] && [ -n "$UW" ] && [ -n "$CW" ] || fail "the log's entries were not found: $(cat "$WORK/entries")"
	[ "$PW" -gt $((PB + TOTAL)) ] || fail "web's placement entry ($PW bytes) is not larger than bare's ($PB) by the files' $TOTAL bytes"
	say "PASS 1.2.9 prints the bytes one placement of the example adds to the log: its entry is $PW bytes, $((PW - PB)) more than the same workload's with no files ($PB bytes), for $TOTAL bytes of files; the workload's own put is $UW bytes, and a change of one file $CW bytes"

	step "Frame (fix round): five workloads at the cap fit one node's set; the sixth, new to the node, loses its files at once with R0115, and plan says so first"
	# Every declared file of every instance on a node travels in one assignment set, in one
	# 4 MiB frame, as base64: a workload at the 512 KiB cap adds about 699 KB, so five fit and
	# a sixth does not. The newcomer loses its files, not the largest; the five keep theirs.
	for i in 1 2 3 4 5; do
		py cap "cap$i" >"$WORK/cap$i.json"
		apply_ok "$WORK/cap$i.json"
		waitv 60 "cap$i" outcome.state converged
	done
	inlog 30 "$A.out" "file cap5/0 generation 1: /etc/cap.bin 524288 bytes"
	py cap cap6 >"$WORK/cap6.json"
	nx 0 plan -f "$WORK/cap6.json" --tenant files
	need "frame: its files add " "the plan of a sixth workload at the cap"
	need "its node is chosen after plan, and on node $NODE they would not fit beside the files there" "the plan of a sixth workload at the cap"
	need "warning[R0115]: workload cap6's declared files fit beside the declared files of no node now ($NODE)" "the plan of a sixth workload at the cap"
	say "$OUT" | grep -E 'frame:|warning\[R0115\]' | cut -c1-250 | sed 's/^/   /'
	L0=$(wc -l <"$A.out")
	S0=$(wc -l <"$D.err")
	apply_ok "$WORK/cap6.json"
	waitv 30 cap6 diagnosis.code R0115
	DL=$(vf cap6 diagnosis.line)
	case $DL in *"cap6's declared files are not sent to node $NODE: with them the node's assignment set would encode to "*" bytes, past the 4128768 bytes one 4 MiB frame of the node protocol carries"*) ;;
	*) fail "cap6's diagnosis line is: $DL" ;; esac
	inlog 30 "$A.out" "secret cap6/0 generation 1: declared-files version 0: not sent: the instance's 1 declared files were not sent: the node's assignment set, with them, would pass the 4194304-byte frame"
	tail -n +$((L0 + 1)) "$A.out" | grep -E '^secret cap[1-5]/0 .*declared-files' && fail "a workload already on the node lost its files"
	for i in 1 2 3 4 5; do
		G=$(vf "cap$i" diagnosis.code)
		[ -z "$G" ] || [ "$G" = "-" ] || fail "cap$i has diagnosis $G after cap6 came"
	done
	tail -n +$((S0 + 1)) "$D.err" "$D.out" 2>/dev/null | grep -q "the declared files of cap6/0 were not sent" || fail "the server's output does not name cap6/0's withheld files"
	say "   cap6: R0115: $DL"
	# One of the five goes: cap6's files fit, are sent, and R0115 ends.
	printf '{"changes":[{"op":"delete","kind":"workload","name":"cap1"}]}' >"$WORK/cap1-del.json"
	apply_ok "$WORK/cap1-del.json"
	inlog 60 "$A.out" "file cap6/0 generation 1: /etc/cap.bin 524288 bytes"
	END=$((SECONDS + 60))
	until G=$(vf cap6 diagnosis.code) && { [ -z "$G" ] || [ "$G" = "-" ]; }; do
		[ "$SECONDS" -ge "$END" ] && fail "cap6's R0115 did not end after cap1 went: $G"
		sleep 0.3
	done
	say "PASS frame: five workloads at the cap (512 KiB each, about 699 KB as base64) run with their files on one node; plan of a sixth warns R0115 that its files fit beside no node's; applied, the sixth, new to the node, is sent no files and R0115 opens on it at once, while the five keep theirs and open nothing; when one of the five goes, the sixth is sent its files and R0115 ends"

	nx 0 status --field undeclared_reads
	[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
	PASSED=1
	say ""
	say "PASS the fake node steps"
	exit 0
fi

# ======================================================================================
# The real steps, on the machine as root. Before the reboot:
# ======================================================================================
if [ "$MODE" = node-before ]; then
	pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && fail "a nextgen server or agent is running on this machine; another run is in progress"
	LINK0=present RUN0=present CG0=present
	ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
	[ -e /run/nextgen ] || RUN0=absent
	[ -e /sys/fs/cgroup/nextgen ] || CG0=absent
	printf 'LINK0=%s RUN0=%s CG0=%s\n' $LINK0 $RUN0 $CG0 >"$WORK/baseline"
	cp /proc/sys/kernel/random/boot_id "$WORK/boot_id"
	[ -e /run/nextgen-files-probe ] && fail "/run/nextgen-files-probe exists before the run"
	STEP=setup
	say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
	seed_image
	# The gateway's certificate, as a domain's wildcard would be, from a test root.
	openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/ca.key" 2>/dev/null &&
		openssl req -x509 -new -key "$WORK/ca.key" -subj "/CN=files.sh test root" -days 2 -out "$WORK/ca.pem" 2>/dev/null &&
		openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/gw.key" 2>/dev/null &&
		openssl req -new -key "$WORK/gw.key" -subj "/CN=*.$ZONE" -out "$WORK/gw.csr" 2>/dev/null &&
		printf 'subjectAltName=DNS:*.%s\n' "$ZONE" >"$WORK/gw.ext" &&
		openssl x509 -req -in "$WORK/gw.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -CAcreateserial -days 2 -extfile "$WORK/gw.ext" -out "$WORK/gw.pem" 2>/dev/null ||
		fail "openssl: the test certificate"
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	printf '%s\n' "$TOKEN_owner" >"$WORK/token.owner"
	"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
	chmod 600 "$WORK/token.owner" "$WORK/token.node"
	mkdir -p "$D" "$A"
	start_server
	node_up
	sessions 1
	printf '{"changes":[{"op":"put","kind":"tenant","name":"files","fields":{"description":"made by scripts/files.sh"}}]}' >"$WORK/tenant.json"
	nx 0 apply -f "$WORK/tenant.json" --tenant root
	printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$WORK/tsig"
	nx 0 secret set tsig --tenant root <"$WORK/tsig"
	# The edge: a gateway on loopback, and a domain whose certificate order goes nowhere (its
	# directory is on loopback); the agent's test certificate serves the route meanwhile.
	printf '{"changes":[{"op":"put","kind":"gateway","name":"home","fields":{"node":"%s","address":"127.0.0.1"}},{"op":"put","kind":"domain","name":"files","fields":{"domain":"%s","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k","directory":"https://127.0.0.1:1/directory"}}]}' "$NODE" "$ZONE" >"$WORK/edge.json"
	nx 0 apply -f "$WORK/edge.json" --tenant root

	step "1.2.1 The example: plan's lines, and each file through the gateway"
	py web "$EX" "$ZONE" >"$WORK/web.json"
	nx 0 plan -f "$WORK/web.json" --tenant files
	expect_plan
	need "files: 7, $TOTAL bytes in all of a cap of 524288 (512 KiB)" "plan of the example"
	has "A page served from files" && fail "plan printed a file's content: $OUT"
	apply_ok "$WORK/web.json"
	I1=$IDX
	waitv 180 web outcome.state converged
	served 60
	E1=$(eid)
	C=$(rx "$E1" cat /etc/nginx/conf.d/default.conf | sha256sum | cut -c1-64)
	[ "$C" = "$(grep '/default.conf ' "$WORK/expect" | cut -d' ' -f3)" ] || fail "the config in the sandbox has sha256 $C, not plan's"
	say "PASS 1.2.1 plan of the example prints the site's six paths and the config's with sizes and digests and the total against the cap; after apply, each file fetched through the gateway has the digest plan printed (the config, which is not served, read in the sandbox)"

	step "1.2.3 The binary file comes back byte for byte"
	cmp "$WORK/got/logo.png" "$LOGO" || fail "logo.png through the gateway differs from the example's"
	say "PASS 1.2.3 the binary file comes back byte for byte ($(wc -c <"$LOGO" | tr -d ' ') bytes of logo.png, compared with cmp)"

	step "1.2.5 Inside the sandbox: the declared mode and owner, and no write"
	M1=$(rx "$E1" stat -c '%a %u %g' /etc/nginx/conf.d/default.conf)
	M2=$(rx "$E1" stat -c '%a %u %g' /usr/share/nginx/html/app.js)
	M3=$(rx "$E1" stat -c '%a %u %g' /usr/share/nginx/html/logo.png)
	U=$(rx "$E1" id -u)
	say "   the process runs as $U; default.conf: $M1; app.js: $M2; logo.png: $M3 (mode, owner, group)"
	[ "$M1" = "440 101 101" ] || fail "default.conf is \"$M1\", want 440 101 101 (mode 0440, the process's user)"
	[ "$M2" = "444 0 101" ] || fail "app.js is \"$M2\", want 444 0 101 (owner 0, declared)"
	[ "$M3" = "444 101 101" ] || fail "logo.png is \"$M3\", want 444 101 101 (the default mode and owner)"
	# The owner may change a file's mode and times, so only the read-only bind stops these two.
	W1=$(rx "$E1" chmod 0640 /etc/nginx/conf.d/default.conf 2>&1) && fail "the file's owner in the sandbox changed default.conf's mode"
	W2=$(rx "$E1" touch -c /etc/nginx/conf.d/default.conf 2>&1) && fail "the file's owner in the sandbox changed default.conf's times"
	W3=$(rx "$E1" sh -c 'echo x >> /usr/share/nginx/html/index.html' 2>&1) && fail "the process's user wrote to index.html"
	case "$W1 | $W2" in *"Read-only file system"*" | "*"Read-only file system"*) ;; *) fail "the owner's chmod and touch did not fail with a read-only file system: $W1 | $W2" ;; esac
	say "   as the process's user, the owner of default.conf: chmod: $(say "$W1" | tail -1 | cut -c1-90); touch: $(say "$W2" | tail -1 | cut -c1-90); an append to index.html: $(say "$W3" | tail -1 | cut -c1-90)"
	# Root in the sandbox with the capabilities that pass over modes and owners.
	W4=$(rx --user 0:0 --cap CAP_DAC_OVERRIDE --cap CAP_FOWNER "$E1" sh -c 'grep CapEff /proc/self/status; echo x >> /usr/share/nginx/html/index.html' 2>&1) && fail "root in the sandbox with CAP_DAC_OVERRIDE wrote to index.html: $W4"
	case $W4 in *"Read-only file system"*) ;; *) fail "root's append with CAP_DAC_OVERRIDE did not fail with a read-only file system: $W4" ;; esac
	say "   as root with CAP_DAC_OVERRIDE and CAP_FOWNER ($(say "$W4" | grep CapEff | tr -s ' \t' ' ')): append: $(say "$W4" | tail -1 | cut -c1-90)"
	served 10
	# On the node: the copies are in the execution's own directory, 0700 and root's, and no
	# mount of them is in the node's mount table: the binds are runsc's, in its own namespace.
	FD=$A/exec/$E1/files
	[ "$(stat -c '%a %u' "$A/exec/$E1")" = "700 0" ] && [ "$(stat -c '%a %u' "$FD")" = "700 0" ] || fail "the execution's directory or its files directory is not 0700 and root's: $(stat -c '%n %a %u' "$A/exec/$E1" "$FD")"
	grep -q "$FD" /proc/self/mountinfo && fail "the node's mount table holds the files directory: $(grep "$FD" /proc/self/mountinfo | head -1)"
	say "PASS 1.2.5 inside the sandbox the file has the declared mode and owner, and a write to it fails (as the file's owner, and as root there with CAP_DAC_OVERRIDE: the file system is read-only; the copies on the node are in a 0700 directory of root's, and nothing of them is mounted in the node's mount table)"

	step "1.2.8 The page answers on IPv6, and without the listen line R0110 opens"
	AD=$(vf web instance.address)
	case $AD in *:*) ;; *) fail "the instance's address is \"$AD\", not IPv6" ;; esac
	DG=$(vf web diagnosis.code)
	[ -z "$DG" ] || [ "$DG" = none ] || fail "web has diagnosis $DG open"
	say "   the gateway dials the instance at [$AD]:8080, its only backend address; no diagnosis is open"
	py web "$EX" "$ZONE" nolisten >"$WORK/web-v4.json"
	nx 0 plan -f "$WORK/web-v4.json" --tenant files
	need "file /etc/nginx/conf.d/default.conf: changed" "the plan without the listen line"
	apply_ok "$WORK/web-v4.json"
	waitv 120 web diagnosis.code R0110
	DL=$(vf web diagnosis.line)
	case $DL in *"port 8080 accepts connections on IPv4 only"*) ;; *) fail "R0110 does not name port 8080: $DL" ;; esac
	say "   without the line: $(say "$DL" | head -1 | cut -c1-200)"
	apply_ok "$WORK/web.json"
	waitv 180 web outcome.state converged
	served 60
	DG=$(vf web diagnosis.code)
	[ -z "$DG" ] || [ "$DG" = none ] || fail "web still has diagnosis $DG open with the listen line back"
	say "PASS 1.2.8 the example's page answers on IPv6 and has no R0110; with the listen line taken out of the declared config, R0110 opens and names the port"

	step "1.2.2 One file changed: plan says restart and shows both digests; get --at the earlier index"
	cp "$WORK/expect" "$WORK/expect.1"
	OLD=$(grep '/index.html ' "$WORK/expect.1" | cut -d' ' -f3)
	py web "$EX" "$ZONE" index="Home, changed" >"$WORK/web2.json"
	python3 -I "$WORK/files.py" expect "$WORK/web2.json" >"$WORK/expect.2"
	NEW=$(grep '/index.html ' "$WORK/expect.2" | cut -d' ' -f3)
	nx 0 plan -f "$WORK/web2.json" --tenant files
	need "sha256 $OLD -> $NEW" "the plan of a changed file"
	need "restart: a restart at a new placement generation" "the plan of a changed file"
	GB=$(vf web instance.generation)
	EB=$(eid)
	nx 0 status --field last
	IB=$OUT
	apply_ok "$WORK/web2.json"
	waitv 60 web instance.generation $((GB + 1))
	waitv 180 web outcome.state converged
	cp "$WORK/expect.2" "$WORK/expect"
	served 60
	nx 0 get workload web --tenant files --at "$IB" --field files
	say "$OUT" | py files-at >"$WORK/at.1"
	grep -q "/usr/share/nginx/html/index.html [0-9]* $OLD\$" "$WORK/at.1" || fail "get --at $IB shows index.html as $(grep index.html "$WORK/at.1"), want sha256 $OLD"
	say "PASS 1.2.2 one file changed: plan says the workload restarts and shows both digests; the new bytes are served; get --at the earlier index shows the old digest ($IB: ${OLD:0:16}..., now ${NEW:0:16}...)"

	step "The ended execution's kept folder: no files, no mount, no copy"
	K=$A/exec/$EB
	[ -d "$K" ] || fail "the ended execution's folder $EB is not kept"
	[ -e "$K/files" ] && fail "the ended execution still has its files directory: $(ls -la "$K/files" | head -3)"
	[ -e "$K/bundle" ] && fail "the ended execution still has its bundle"
	grep -q "$K" /proc/self/mountinfo && fail "the node's mount table holds the ended execution's folder"
	grep -rqF "A page served from files" "$K" && fail "a copy of a declared file's content is in the kept folder: $(grep -rlF "A page served from files" "$K")"
	python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); n=r.get("files") or []; assert len(n)==7, n; a=r.get("assignment",{}); assert all(not f.get("content") for f in a.get("files",[])), "content in the record"; print(" ".join("%s:%d" % (f["path"].rsplit("/",1)[-1], f["bytes"]) for f in n))' "$K/record.json" >"$WORK/notes" || fail "the kept record: $(cat "$WORK/notes")"
	say "   left in $(basename "$K"): $(ls "$K" | tr '\n' ' ')(the record's notes: $(cat "$WORK/notes"))"
	say "PASS ended: after an end, the execution's folder keeps its record (each file's path, size and sha256, no content) and its log, for three generations; no files directory, no bundle, nothing mounted"

	step "1.2.7 A file under a symlink in the image is not written through it"
	L=$(rx "$(eid)" readlink /var/run)
	case $L in /run | ../run) ;; *) fail "the image's /var/run is \"$L\", not a symlink to /run: this step needs a symlink in the image" ;; esac
	printf '{"changes":[{"op":"put","kind":"workload","name":"trap","fields":{"image":"%s","ports":[{"port":8080}],"memory":"128Mi","files":[{"path":"/var/run/nextgen-files-probe/x.conf","text":"through the link\\n"}]}}]}' "$IMAGE" >"$WORK/trap.json"
	apply_ok "$WORK/trap.json"
	waitv 120 trap diagnosis.code R0114
	TL=$(vf trap diagnosis.line)
	case $TL in *"could not deliver its file /var/run/nextgen-files-probe/x.conf"*) ;; *) fail "R0114 does not name the path: $TL" ;; esac
	nx 0 view workload trap --tenant files
	need "the node said: /var/run is a symbolic link in the image" "the view of trap"
	TL="$TL; $(say "$OUT" | grep -o 'the node said: .*' | head -1)"
	[ -e /run/nextgen-files-probe ] && fail "the node's /run/nextgen-files-probe exists: the file was written through the image's link"
	ST=$(vf trap instance.state)
	[ "$ST" = running ] && fail "trap is running"
	say "   $(say "$TL" | head -2 | tr '\n' ' ' | cut -c1-260)"
	printf '{"changes":[{"op":"delete","kind":"workload","name":"trap"}]}' >"$WORK/trap-del.json"
	apply_ok "$WORK/trap-del.json"
	say "PASS 1.2.7 a file whose path lies under a symlink in the image is not written through it; the instance does not start, and the diagnosis names the path (instance $ST; nothing at /run/nextgen-files-probe on the node)"

	step "1.2.6, first half: an agent restart"
	E2=$(eid)
	SP=$(pgrep -f "supervise.* $A/exec/$E2\$" | head -1)
	[ -n "$SP" ] || fail "no supervisor runs for execution $E2"
	node_down
	node_up
	sessions 1
	sleep 3
	[ "$(eid)" = "$E2" ] || fail "the execution changed across the agent restart: $E2 -> $(eid)"
	[ "$(pgrep -f "supervise.* $A/exec/$E2\$" | head -1)" = "$SP" ] || fail "the execution's supervisor changed across the agent restart"
	[ -d "$A/exec/$E2/files" ] || fail "the files directory is gone after the agent restart"
	served 30
	say "   after the agent restart: the same execution ($E2) and supervisor ($SP), its files served with the same digests"
	cp "$WORK/expect" "$WORK/expect.before-reboot"
	printf '%s\n' "$(vf web instance.generation)" >"$WORK/gen.before-reboot"
	printf '%s\n' "$E2" >"$WORK/eid.before-reboot"
	# The server and the agent stop; the instance runs on until the reboot.
	kill -TERM "$GPID" "$NPID" 2>/dev/null
	wait "$GPID" "$NPID" 2>/dev/null
	kill -TERM "$PID"
	wait "$PID" 2>/dev/null
	GPID="" NPID="" PID=""
	say "ok the agent restart; the server, the agent and the gateway stopped for the reboot"
	exit 0
fi

# ======================================================================================
# After the reboot.
# ======================================================================================
if [ "$MODE" = node-after ]; then
	STEP="1.2.6, second half: after the reboot"
	step "$STEP"
	cmp -s /proc/sys/kernel/random/boot_id "$WORK/boot_id" && fail "the machine was not rebooted"
	cp "$WORK/expect.before-reboot" "$WORK/expect"
	start_server
	node_up
	sessions 1
	G0=$(cat "$WORK/gen.before-reboot")
	waitv 180 web instance.generation $((G0 + 1))
	waitv 180 web outcome.state converged
	served 60
	E3=$(eid)
	[ -d "$A/exec/$E3/files" ] || fail "the new generation has no files directory"
	# The reboot ended the earlier execution with no clean-up; the agent's start cleans it.
	E2=$(cat "$WORK/eid.before-reboot")
	[ -d "$A/exec/$E2" ] || fail "the execution the reboot ended ($E2) is not kept"
	[ -e "$A/exec/$E2/files" ] && fail "the execution the reboot ended still has its files directory after the agent's start"
	say "   the execution the reboot ended keeps $(ls "$A/exec/$E2" | tr '\n' ' ')and no files directory"
	say "PASS 1.2.6 after an agent restart the instance still runs with its files, and after a reboot the next generation has them (generation $G0 -> $((G0 + 1)), each file served with its digest; the generation the reboot ended has no files left)"
	nx 0 status --field undeclared_reads
	[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
	PASSED=1
	exit 0
fi
