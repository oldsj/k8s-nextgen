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
# workloads at the cap on one node, where the sixth loses its files to the frame (R0115). Since
# release 11 the cap steps run on a fake node held to protocol 14, and two groups follow
# (plans/release-11.md): F1, each content stored once in its tenant; and F2, on a fresh store
# with a second fake node, a node at 15 sent each file by digest, asking for each content it
# lacks once, refused one its set does not use, and a restore order's key identifier.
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
# not here: the supervisor runs it. FILES_SSH_CONFIG names an ssh config file for FILES_SSH.
#
# Since release 11 the agent speaks protocol 15, and the real steps add five (plans/release-11.md,
# F3): the bytes of one content changed as they come, by the agent's test hook
# NEXTGEN_TEST_FILE_LIE (a file that names the digest; only with NEXTGEN_TEST_HOOKS=1), so it
# writes nothing and the instance does not start; a deleted workload's copies removed from the
# node's copy; the instance placed again after the reboot started with no content fetched; R0112
# for backups that do not open, naming the root key the restore order gave, with a target on
# loopback (rest-server, its tarball checked against a pinned SHA-256) and a volume group on a
# loop device; and every content fetched once while the node holds it.
#
# It needs bash 3.2, python3, and on the machine curl, openssl, setpriv and skopeo, and for
# the R0112 step restic, lvm2 and the network to fetch rest-server; it prints each step's
# result and on any failure prints the step and exits 1. Every server runs with the test
# hooks, and an undeclared read by a controller (C0101) fails the script.
#
# What it relies on from nextgen:
#   - plan's lines under a workload: "files: N, B bytes in all of a cap of 524288 (512 KiB)...",
#     "file PATH: B bytes, sha256 H, mode M, owner O", and for a changed file "file PATH:
#     changed, B -> B2 bytes, sha256 H -> H2"; the field's own line shows no content;
#   - each refusal "error[P0104] NAME.files[I].FIELD ..." or "error[P0104] NAME.files ...";
#   - plan's "frame: ..." line under a workload, "frame: a node below protocol 15 is sent each
#     stored file inline, as base64: ..." and "warning[R0115]: ..."; the server's line
#     "the declared files of NAME/0 were not sent";
#   - the fake node's line "file NAME/0 generation G: PATH B bytes sha256 H mode M user U" and
#     "secret NAME/0 generation G: declared-files version 0: not sent: ..."; at protocol 15 its
#     lines "assignment set version V: B bytes as sent, N declared files, M of them by digest",
#     "fetched file content sha256 H, B bytes" and "test ask: content sha256 H: ...", and the
#     server's "node N: file content sha256 H sent, B bytes, ..." and "node N: file request
#     refused: content sha256 H ..."; the fake node's orders file, "restore ... key_id K";
#   - `view workload NAME --field` instance.generation, instance.state, instance.id,
#     instance.address, outcome.state, diagnosis.code, diagnosis.line, ready;
#   - `get workload NAME --at INDEX --field files`; `log read --dir D`, each entry's "bytes" and
#     its rows' names ("NAME/0.G" for a placement); `status --field last`;
#   - the real agent's lines "welcomed S, protocol P", "file content sha256 H of tenant T:
#     asked, ...", "...: fetched, B bytes, checked and kept", "...: removed from the node's
#     copy: ...", "...: not kept: the bytes the control plane sent ..." and "test hook: content
#     sha256 H came with its first byte changed"; its copy DIR/file-contents/root.TENANT/SHA256;
#     `backup key check`'s "key K" and "repository key R ..." lines.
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
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6${FILES_SSH_CONFIG:+ -F $FILES_SSH_CONFIG}"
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
	# F3's R0112 step: its target and its volume group on a loop device.
	pkill -TERM -f "^$WORK/rs/rest-server " 2>/dev/null
	if [ -s "$WORK/vg" ]; then
		vgremove -qq -f "$(cat "$WORK/vg")" 2>/dev/null
		[ -s "$WORK/loop" ] && pvremove -qq "$(cat "$WORK/loop")" 2>/dev/null
		[ -s "$WORK/loop" ] && losetup -d "$(cat "$WORK/loop")" 2>/dev/null
		say "volume group $(cat "$WORK/vg"): $(vgs "$(cat "$WORK/vg")" >/dev/null 2>&1 && echo present || echo removed); loop device $(cat "$WORK/loop" 2>/dev/null): $(losetup "$(cat "$WORK/loop" 2>/dev/null)" >/dev/null 2>&1 && echo present || echo detached)"
		rm -f "$WORK/vg" "$WORK/loop"
	fi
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
# still_index: the store's last index in B4, once two reads 3 s apart are equal: a step that
# shows a refusal wrote nothing by an unmoved index waits for the controllers' decisions on
# earlier steps first (an outcome that converges, a certificate's diagnosis).
still_index() {
	B4=
	for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
		nx 0 status --field last
		[ "$OUT" = "$B4" ] && return 0
		B4=$OUT
		sleep 3
	done
	nx 0 status --field last
	B4=$OUT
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

def cname(b):  # the file_content that holds b: its SHA-256 in base32, lower case, unpadded
    return base64.b32encode(hashlib.sha256(b).digest()).decode().rstrip("=").lower()

def lines(files):
    for f in files:
        if f.get("content"):  # stored since release 11: the digest is in the content's name
            name = f["content"].upper()
            print(f["path"], f["size"], base64.b32decode(name + "=" * (-len(name) % 8)).hex())
            continue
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
    if "extra" in opts:
        w["fields"]["files"].append({"path": "/usr/share/nginx/html/extra.txt", "text": opts["extra"]})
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
# Release 11, F1 (plans/release-11.md): declared files stored once by digest.
elif cmd == "cnames":  # cnames FILE: each declared file's content name, SHA-256 and bytes
    for f in load(args[0])["changes"][0]["fields"]["files"]:
        b = content(f)
        print(cname(b), hashlib.sha256(b).hexdigest(), len(b))
elif cmd == "small":  # small NAME TEXT: a workload with one file, /etc/shared.conf
    print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": args[0], "fields": {
        "image": "docker.io/library/busybox:1.37", "files": [{"path": "/etc/shared.conf", "text": args[1]}]}}]}))
elif cmd == "kept":  # kept TEXT1 TEXT2 [ENV]: workload kept with two files, and env V=ENV
    fields = {"image": "docker.io/library/busybox:1.37", "files": [
        {"path": "/etc/kept/one.conf", "text": args[0]}, {"path": "/etc/kept/two.conf", "text": args[1]}]}
    if len(args) > 2:
        fields["env"] = {"V": args[2]}
    print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": "kept", "fields": fields}]}))
elif cmd == "page":  # page NAME VERSION [env=V] [nofile] [size=N]: a workload with one text file
    # of N bytes (204800) that does not repeat, from a SHA-256 chain of NAME/VERSION
    opts = dict(a.split("=", 1) if "=" in a else (a, "") for a in args[2:])
    n, h, parts, have = int(opts.get("size", 204800)), (args[0] + "/" + args[1]).encode(), [], 0
    while have < n:
        h = hashlib.sha256(h).digest()
        parts.append(h.hex())
        have += 64
    fields = {"image": "docker.io/library/busybox:1.37"}
    if "nofile" not in opts:
        fields["files"] = [{"path": "/etc/page.txt", "text": "".join(parts)[:n]}]
    if "env" in opts:
        fields["env"] = {"V": opts["env"]}
    print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": args[0], "fields": fields}]}))
elif cmd == "storesize":  # storesize DIR: the log's segments and state.db, in bytes
    import os
    t = os.path.getsize(os.path.join(args[0], "state.db"))
    for dp, _, fs in os.walk(os.path.join(args[0], "raft")):
        t += sum(os.path.getsize(os.path.join(dp, f)) for f in fs if f.endswith(".seg"))
    print(t)
elif cmd == "placements":  # placements NAME: from `log read` on stdin, the bytes of each entry
    # that writes a placement of NAME (NAME/0.G): G BYTES
    for l in sys.stdin:
        d = json.loads(l)
        for r in (d.get("entry") or {}).get("rows", []):
            if r.get("op") == "insert" and r.get("n", "").startswith(args[0] + "/0."):
                print(r["n"].split(".")[-1], d["bytes"])
elif cmd == "tombs":  # tombs NAME...: from `log read` on stdin, the log index of each tombstone of NAME
    want = set(args)
    for l in sys.stdin:
        d = json.loads(l)
        for r in (d.get("entry") or {}).get("rows", []):
            if r.get("op") == "tombstone" and r.get("n") in want:
                print(r["n"], d["index"])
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
# node_up [FLAGS]: the fake node, or the agent and then the gateway as nobody; FLAGS go to either.
node_up() {
	if [ "$MODE" = fake ]; then
		NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
			--script "web=listen:8080,bare=listen:8080,once=exit:0" --time-scale "$SCALE" "$@" >>"$A.out" 2>&1 &
		NPID=$!
		return
	fi
	# F3's test hooks: NEXTGEN_TEST_FILE_LIE, a content whose digest $WORK/lie names comes with a
	# byte changed; NEXTGEN_TEST_FILE_ASK_AS, the one $WORK/askas names is asked for as another instance.
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_FILE_LIE="$WORK/lie" NEXTGEN_TEST_FILE_ASK_AS="$WORK/askas" NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" \
		--image-cache "$CACHE" --gateway-user nobody --gateway-test-cert "$WORK/gw.pem" --gateway-test-key "$WORK/gw.key" "$@" >>"$A.out" 2>&1 &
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
eidof() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; } # eidof NAME, in tenant files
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
	still_index # the controllers may still be deciding for the steps before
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
	# Since release 11 (F1) the placement copies each file's reference, not its bytes: the bytes
	# are in the workload's first put, which stores each content once.
	[ "$PW" -lt $((PB + 4096)) ] || fail "web's placement entry ($PW bytes) is not within 4 KiB of bare's ($PB): it carries the files' bytes"
	[ "$UW" -gt "$TOTAL" ] || fail "web's first put ($UW bytes) does not carry the files' $TOTAL bytes"
	say "PASS 1.2.9 prints the bytes one placement of the example adds to the log: its entry is $PW bytes, $((PW - PB)) more than the same workload's with no files ($PB bytes), for $TOTAL bytes of files, which since release 11 it refers to and does not copy; the workload's own put, which stores each content once, is $UW bytes, and a change of one file $CW bytes"

	step "Frame (fix round): five workloads at the cap fit one node's set; the sixth, new to the node, loses its files at once with R0115, and plan says so first"
	# Every declared file of every instance on a node travels in one assignment set, in one
	# 4 MiB frame, as base64: a workload at the 512 KiB cap adds about 699 KB, so five fit and
	# a sixth does not. The newcomer loses its files, not the largest; the five keep theirs.
	# Since release 11 (F2) a node at protocol 15 is sent each stored file by digest and asks
	# for what it lacks, so this holds for a node below 15 only: the step runs on one held to 14.
	node_down
	sessions 0
	L14=$(wc -l <"$A.out")
	S14=$(cat "$D.out" "$D.err" 2>/dev/null | wc -l)
	node_up --protocol 10-14
	sessions 1
	for i in 1 2 3 4 5; do
		py cap "cap$i" >"$WORK/cap$i.json"
		apply_ok "$WORK/cap$i.json"
		waitv 60 "cap$i" outcome.state converged
	done
	inlog 30 "$A.out" "file cap5/0 generation 1: /etc/cap.bin 524288 bytes"
	py cap cap6 >"$WORK/cap6.json"
	nx 0 plan -f "$WORK/cap6.json" --tenant files
	need "frame: its files add " "the plan of a sixth workload at the cap"
	# Plan cannot tell that this node is held to 14: what it says of R0115 here is checked
	# beside the twenty-five pages on a node at 15, after them ("F2 Plan's R0115 warning").
	say "$OUT" >"$WORK/cap6.plan"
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
	say "PASS frame: five workloads at the cap (512 KiB each, about 699 KB as base64) run with their files on one node; plan of a sixth gives its frame line (what it says of R0115 is checked after the twenty-five pages); applied, the sixth, new to the node, is sent no files and R0115 opens on it at once, while the five keep theirs and open nothing; when one of the five goes, the sixth is sent its files and R0115 ends"

	# What the node held to 14 was sent: every file inline, nothing by digest, nothing fetched.
	tail -n +$((L14 + 1)) "$A.out" | grep -E '^(fetched file content|assignment set version|test ask)' && fail "the node held to 14 was sent a set by digest or fetched a content"
	# Its running instances' files (instances.json keeps ended executions of earlier sessions too).
	DG=$(python3 -I -c 'import json,sys; print(" ".join(x["assignment"]["name"] + ":" + f["path"] for x in json.load(open(sys.argv[1]))["instances"] for f in x["assignment"].get("files") or [] if f.get("digest")))' "$A/instances.json")
	[ -z "$DG" ] || fail "the node held to 14 was sent a file by digest: $DG"
	cat "$D.out" "$D.err" 2>/dev/null | tail -n +$((S14 + 1)) | grep -F "node $NODE: file " && fail "the server answered a file request of the node held to 14"
	N14=$(tail -n +$((L14 + 1)) "$A.out" | grep -c '^file cap[2-6]/0 generation 1: /etc/cap.bin 524288 bytes sha256 ')
	[ "$N14" -ge 5 ] || fail "the node held to 14 printed $N14 lines of cap2 to cap6's files, want 5 or more"
	say "PASS a fake node held to version 14 is sent the bytes inline, and the sixth workload at the cap opens R0115, as before (the frame step above, run on a node at --protocol 10-14: no set by digest, no fetch and no file request, each cap's 524288 bytes printed with its digest)"
	node_down
	sessions 0
	node_up
	sessions 1

	# ==================================================================================
	# Release 11, F1 (plans/release-11.md, "F1. Stored once"): each distinct declared content
	# is stored once in the declaring tenant, as a file_content named by its SHA-256, and a
	# file refers to it. Since F2 a node at 15 is sent it by digest and asks for it.
	# ==================================================================================
	# as TOKEN WANT ARGS...: nextgen ARGS with another token.
	as() {
		local tk=$1 want=$2
		shift 2
		OUT=$(NEXTGEN_TOKEN=$tk "$BIN" "$@" --dir "$D" 2>&1)
		CODE=$?
		[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
	}
	idx() { say "$OUT" | sed -n 's/^committed at index \([0-9.]*\).*/\1/p' | head -1; }

	step "F1 Plan: each file's size and digest as before, which contents are new and which the tenant holds, and no content"
	# webcopy declares web's seven files as web holds them now, and one file of its own.
	py web "$EX" - name=webcopy index="Home, held" extra="F1 extra file" >"$WORK/webcopy.json"
	py expect "$WORK/webcopy.json" >"$WORK/expect.copy"
	nx 0 plan -f "$WORK/webcopy.json" --tenant files
	while read -r p n h; do
		want="stored: already in this tenant"
		case $p in */extra.txt) want="stored: new, $n bytes" ;; esac
		say "$OUT" | grep -F "file $p: $n bytes, sha256 $h, mode " | grep -qF "; $want" || fail "plan of webcopy: file $p does not say \"$n bytes, sha256 $h\" and \"$want\": $(say "$OUT" | grep -F "file $p:")"
	done <"$WORK/expect.copy"
	XN=$(py cnames "$WORK/webcopy.json" | tail -1 | cut -d' ' -f1)
	need "+ file_content $XN (new)" "plan of webcopy"
	need 'text (field 3) = "13 characters, not shown"' "plan of webcopy"
	[ "$(say "$OUT" | grep -c '^+ file_content ')" = 1 ] || fail "plan of webcopy stores $(say "$OUT" | grep -c '^+ file_content ') contents, want 1: $OUT"
	need "files quota: tenant root/files holds " "plan of webcopy"
	has "A page served from files" && fail "plan printed a file's content: $OUT"
	has "F1 extra file" && fail "plan printed the new file's content: $OUT"
	say "$OUT" | grep -E 'extra.txt|index.html|^\+ file_content|text \(field|files quota' | cut -c1-200 | sed 's/^/   /'
	say "PASS plan prints each file's size and digest as before, says which contents are new and which the tenant holds, and prints no content (webcopy: 7 files \"stored: already in this tenant\", 1 \"stored: new, 13 bytes\", one file_content to create, its text shown as \"13 characters, not shown\")"

	step "F1 Two workloads in one tenant share one content; it stays while one uses it, and goes in the entry that drops its last use"
	py small s1 "shared by two" >"$WORK/s1.json"
	py small s2 "shared by two" >"$WORK/s2.json"
	read -r SN SH _ <<EOF
$(py cnames "$WORK/s1.json")
EOF
	apply_ok "$WORK/s1.json"
	need "insert file_content $SN " "apply of s1"
	nx 0 plan -f "$WORK/s2.json" --tenant files
	need "file /etc/shared.conf: 13 bytes, sha256 $SH, mode 0444, owner the process's; stored: already in this tenant" "plan of s2"
	apply_ok "$WORK/s2.json"
	has "file_content" && fail "s2's apply wrote a content: $OUT"
	nx 0 files --tenant files
	need "sha256 $SH 13 bytes: 2 files, workload s1, s2" "files after s2"
	py small s1 "s1 alone" >"$WORK/s1b.json"
	apply_ok "$WORK/s1b.json"
	has "file_content $SN" && fail "the content went while s2 still uses it: $OUT"
	nx 0 files --tenant files
	need "sha256 $SH 13 bytes: 1 file, workload s2" "files after s1 dropped it"
	py small s2 "s2 alone" >"$WORK/s2b.json"
	nx 0 plan -f "$WORK/s2b.json" --tenant files
	need "content sha256 $SH, 13 bytes: no longer used, removed" "plan of s2 dropping it"
	apply_ok "$WORK/s2b.json"
	need "retired file_content $SN " "apply of s2 dropping it"
	DROP=$IDX
	nx 1 get file_content "$SN" --tenant files
	say "PASS two workloads in one tenant that declare the same file share one content; when one drops it the content stays; when the last drops it the content goes in the same entry (content sha256 ${SH:0:12}..., 2 files then 1; retired at index $DROP, the entry of s2's change)"

	step "F1 fix: a changes file repeats an unchanged workload beside one it changes or deletes, the two sharing a content"
	# m1 declares four files, and m2 to m5 each declare the bytes of one of them, so each content
	# has two users: m1 and one other. Each changes file below repeats m1 as it was declared,
	# beside m2 or m3 changed off its content, or m4 or m5 deleted; m1 is first in two files and
	# last in two. Before the fix each was refused P0301: m1's dropped put still counted as part
	# of the changeset, so its content was retired under it.
	fl() { printf '{"path":"/etc/%s.conf","text":"%s"}' "$1" "$2"; }
	wl() { printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37","files":[%s]}}' "$1" "$2"; }
	MW=$(wl m1 "$(fl a 'shared by m1 and m2'),$(fl b 'shared by m1 and m3'),$(fl c 'shared by m1 and m4'),$(fl d 'shared by m1 and m5')")
	printf '{"changes":[%s,%s,%s,%s,%s]}\n' "$MW" "$(wl m2 "$(fl a 'shared by m1 and m2')")" "$(wl m3 "$(fl b 'shared by m1 and m3')")" \
		"$(wl m4 "$(fl c 'shared by m1 and m4')")" "$(wl m5 "$(fl d 'shared by m1 and m5')")" >"$WORK/m.json"
	py cnames "$WORK/m.json" >"$WORK/m.cn" # m1's four contents, in the order of m2 to m5
	apply_ok "$WORK/m.json"
	for w in m1 m2 m3 m4 m5; do waitv 60 "$w" outcome.state converged; done
	MG=$(vf m1 instance.generation)
	while read -r cn h n; do inlog 20 "$A.out" "sha256 $h "; done <"$WORK/m.cn"
	grep -F "file m1/0 " "$A.out" | sort -u >"$WORK/m1.sent.0"
	[ "$(wc -l <"$WORK/m1.sent.0" | tr -d ' ')" = 4 ] || fail "the node was sent m1's files as: $(cat "$WORK/m1.sent.0"); want four lines, at generation $MG"
	MS0=$(grep -cF "file m1/0 " "$A.out")
	nx 0 files --tenant files
	i=1
	while read -r cn h n; do
		i=$((i + 1))
		need "sha256 $h $n bytes: 2 files, workload m1, m$i" "files after m1 to m5"
	done <"$WORK/m.cn"
	printf '{"changes":[%s,%s]}\n' "$MW" "$(wl m2 "$(fl a 'm2 alone')")" >"$WORK/m.1"
	printf '{"changes":[%s,%s]}\n' "$(wl m3 "$(fl b 'm3 alone')")" "$MW" >"$WORK/m.2"
	printf '{"changes":[%s,{"op":"delete","kind":"workload","name":"m4"}]}\n' "$MW" >"$WORK/m.3"
	printf '{"changes":[{"op":"delete","kind":"workload","name":"m5"},%s]}\n' "$MW" >"$WORK/m.4"
	i=0
	while read -r cn h n <&3; do
		i=$((i + 1))
		nx 0 plan -f "$WORK/m.$i" --tenant files
		need "= workload m1 " "plan of changes file $i"
		need "(unchanged)" "plan of changes file $i"
		has "$cn" && fail "plan of changes file $i names m1's content $cn: $OUT"
		has "content sha256 $h, " && fail "plan of changes file $i removes m1's content: $OUT"
		apply_ok "$WORK/m.$i"
		has "$cn" && fail "changes file $i wrote m1's content $cn: $OUT"
		has " workload m1 " && fail "changes file $i wrote m1: $OUT"
		nx 0 get file_content "$cn" --tenant files
	done 3<"$WORK/m.cn"
	# The node: m2 and m3 restarted with their own bytes, m4 and m5 gone; m1 untouched.
	for w in m2 m3; do
		printf '%s alone' "$w" >"$WORK/$w.alone"
		inlog 20 "$A.out" " 8 bytes sha256 $(sha256f "$WORK/$w.alone") "
	done
	END=$((SECONDS + 60))
	until "$BIN" log read --dir "$D" --from 1 2>/dev/null | py tombs m4 m5 >"$WORK/m.tombs" && [ "$(wc -l <"$WORK/m.tombs" | tr -d ' ')" = 2 ]; do
		[ "$SECONDS" -ge "$END" ] && fail "m4 and m5 have no tombstones 60 s after their deletes: $(cat "$WORK/m.tombs")"
		sleep 0.3
	done
	nx 0 files --tenant files
	while read -r cn h n; do
		need "sha256 $h $n bytes: 1 file, workload m1" "files after the four changes files"
	done <"$WORK/m.cn"
	MG2=$(vf m1 instance.generation)
	[ "$MG2" = "$MG" ] || fail "m1's instance went from generation $MG to $MG2"
	grep -F "file m1/0 " "$A.out" | sort -u >"$WORK/m1.sent.1"
	cmp -s "$WORK/m1.sent.0" "$WORK/m1.sent.1" || fail "the node was sent m1's files differently: before $(cat "$WORK/m1.sent.0"); after $(cat "$WORK/m1.sent.1")"
	MS1=$(grep -cF "file m1/0 " "$A.out")
	[ "$MS1" -gt "$MS0" ] || fail "the node printed m1's files $MS1 times, $MS0 before the changes files: its set was not sent again"
	say "PASS a changes file that repeats an unchanged workload beside one it changes, and beside one it deletes, the two sharing a content, is taken: the shared content stays, the unchanged workload's instance keeps its generation, and the node is sent the same bytes (m1 first and last, beside m2 and m3 changed and m4 and m5 deleted; m1 at generation $MG throughout; its four files' lines the same each of the $((MS1 / 4)) times the node printed them; each content then used by m1 alone)"

	step "F1 A deleted workload's contents wait for it and go after it"
	read -r S2N S2H _ <<EOF
$(py cnames "$WORK/s2b.json")
EOF
	printf '{"changes":[{"op":"delete","kind":"workload","name":"s2"}]}' >"$WORK/s2-del.json"
	apply_ok "$WORK/s2-del.json"
	need "retire file_content $S2N " "delete of s2"
	need "$S2N waits for workload s2 " "delete of s2"
	say "$OUT" | grep -F "waits for" | cut -c1-200 | sed 's/^/   /'
	END=$((SECONDS + 60))
	# A retiring object is read as not found at once, so the tombstones in the log are waited for.
	until "$BIN" log read --dir "$D" --from 1 2>/dev/null | py tombs s2 "$S2N" >"$WORK/tombs" && grep -q "^$S2N " "$WORK/tombs"; do
		[ "$SECONDS" -ge "$END" ] && fail "s2's content has no tombstone 60 s after s2's delete: $(cat "$WORK/tombs")"
		sleep 0.3
	done
	nx 1 get workload s2 --tenant files
	nx 1 get file_content "$S2N" --tenant files
	TW=$(sed -n 's/^s2 \([0-9]*\)$/\1/p' "$WORK/tombs") TC=$(sed -n "s/^$S2N \([0-9]*\)\$/\1/p" "$WORK/tombs")
	[ -n "$TW" ] && [ -n "$TC" ] && [ "$TC" -gt "$TW" ] || fail "the tombstones: workload s2 at log index ${TW:-none}, its content at ${TC:-none}; want the content after"
	say "PASS a deleted workload's contents wait for it and go after it (s2's tombstone at log index $TW, its content's at $TC)"

	step "F1 Tenant b declares a file tenant a holds: new, charged, its own object; and a's object is not found with b's token"
	printf '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"made by scripts/files.sh"}},{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/files.sh"}}]}' >"$WORK/ab.json"
	nx 0 apply -f "$WORK/ab.json" --tenant root
	# Tokens below the root, added once their tenants exist: the file is read again and enrolled.
	# The fresh stores below use the file as it was before, which names no tenant they lack.
	cp "$TOK" "$WORK/tokens.base"
	TOKEN_a=$("$BIN" token add --file "$TOK" --person alice --role admin --tenant a | tail -1)
	TOKEN_b=$("$BIN" token add --file "$TOK" --person bob --role admin --tenant b | tail -1)
	for t in a b; do
		eval "tk=\$TOKEN_$t"
		END=$((SECONDS + 20))
		until as "$tk" any list tenant --tenant "$t" && [ "$CODE" = 0 ]; do
			[ "$SECONDS" -ge "$END" ] && fail "the token of tenant $t reads nothing of $t after 20 s: $OUT"
			sleep 0.2
		done
	done
	py page ta iso size=20000 >"$WORK/ta.json"
	sed 's/"name": "ta"/"name": "tb"/' "$WORK/ta.json" >"$WORK/tb.json"
	read -r IN IH _ <<EOF
$(py cnames "$WORK/ta.json")
EOF
	as "$TOKEN_a" 0 apply -f "$WORK/ta.json" --tenant a
	need "insert file_content $IN " "a's apply"
	as "$TOKEN_b" 0 plan -f "$WORK/tb.json" --tenant b
	need "file /etc/page.txt: 20000 bytes, sha256 $IH, mode 0444, owner the process's; stored: new, 20000 bytes" "b's plan"
	need "+ file_content $IN (new)" "b's plan"
	has "already" && fail "b's plan says a content is already held: $OUT"
	has "root/a" && fail "b's plan names tenant a: $OUT"
	as "$TOKEN_b" 0 apply -f "$WORK/tb.json" --tenant b
	need "insert file_content $IN " "b's apply"
	"$BIN" log read --dir "$D" --from 1 2>/dev/null | py entries ta tb >"$WORK/entries.ab"
	EA=$(sed -n 's/^put ta \([0-9]*\) insert$/\1/p' "$WORK/entries.ab" | head -1) EB=$(sed -n 's/^put tb \([0-9]*\) insert$/\1/p' "$WORK/entries.ab" | head -1)
	[ -n "$EA" ] && [ -n "$EB" ] && [ "$EB" -gt 20000 ] && [ "$EA" -gt 20000 ] || fail "the entries: a's ${EA:-none} bytes, b's ${EB:-none}; want each over the file's 20000"
	nx 0 referrers file_content "$IN" --tenant a
	IDA=$(say "$OUT" | sed -n "s/^file_content $IN \([0-9a-f-]*\) in root\/a .*/\1/p")
	as "$TOKEN_b" 0 referrers file_content "$IN" --tenant b
	IDB=$(say "$OUT" | sed -n "s/^file_content $IN \([0-9a-f-]*\) in root\/b .*/\1/p")
	need "workload tb " "b's referrers of its content"
	has "workload ta " && fail "b's content is referred to by a's workload: $OUT"
	[ -n "$IDA" ] && [ -n "$IDB" ] && [ "$IDA" != "$IDB" ] || fail "a's object ${IDA:-none} and b's ${IDB:-none} are not two objects"
	as "$TOKEN_b" any get file_content "$IN" --tenant a
	[ "$CODE" != 0 ] && has "error[H0101]" || fail "b's token reading a's content by name: exit $CODE, $OUT"
	as "$TOKEN_b" any referrers --id "$IDA"
	[ "$CODE" != 0 ] && has "error[H0101]" || fail "b's token reading a's content by identity: exit $CODE, $OUT"
	as "$TOKEN_b" any files --tenant a
	[ "$CODE" != 0 ] && has "error[H0101]" || fail "b's token listing a's contents: exit $CODE, $OUT"
	as "$TOKEN_b" 0 files --tenant b
	need "tenant root/b holds 1 contents, 20000 bytes" "b's files"
	say "PASS tenant b declares a file tenant a holds: b's plan says new, b is charged for it, b holds its own object, and b's token gets the not-found answer for a's (b's entry $EB bytes, a's $EA; objects $IDA and $IDB; H0101 by name, by identity and for a's list)"

	step "F1 A changeset that passes the tenant's files quota is refused, Q0203, and writes nothing"
	printf '{"changes":[{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/files.sh","files":"64Ki"}}]}' >"$WORK/b-quota.json"
	nx 0 apply -f "$WORK/b-quota.json" --tenant root
	py page tb2 big size=70000 >"$WORK/tb2.json"
	# The controllers may still be deciding for the workloads of earlier steps (an outcome that
	# converges some seconds after its instance is ready): wait until the index stands still.
	still_index
	as "$TOKEN_b" 2 plan -f "$WORK/tb2.json" --tenant b
	need "error[Q0203] tb2.files" "plan past the quota"
	need "tenant root/b would hold 90000 bytes of file content after this changeset, past its files quota of 65536 (64Ki): it holds 20000 now, and this changeset stores 70000 new and removes 0" "plan past the quota"
	say "$OUT" | grep -F 'error[Q0203]' | cut -c1-220 | sed 's/^/   /'
	as "$TOKEN_b" any apply -f "$WORK/tb2.json" --tenant b
	[ "$CODE" != 0 ] && has "error[Q0203] tb2.files" || fail "apply past the quota: exit $CODE, $OUT"
	nx 0 status --field last
	[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT"
	say "PASS a changeset that passes the tenant's files quota is refused, Q0203, and writes nothing (tenant b at 64Ki holding 20000 bytes, asked 70000 more; plan and apply refused; the index stays $B4)"

	step "F1 A person's put or delete of a file_content is refused, P0409"
	still_index
	printf '{"changes":[{"op":"put","kind":"file_content","name":"c1","fields":{"sha256":"%s","size":13,"text":"shared by two"}}]}' "$SH" >"$WORK/c-put.json"
	nx 2 plan -f "$WORK/c-put.json" --tenant files
	need "error[P0409] c1:" "a put of a file_content"
	nx any apply -f "$WORK/c-put.json" --tenant files
	[ "$CODE" != 0 ] && has "error[P0409] c1:" || fail "apply of a put of a file_content: exit $CODE, $OUT"
	read -r S1N _ <<EOF
$(py cnames "$WORK/s1b.json")
EOF
	printf '{"changes":[{"op":"delete","kind":"file_content","name":"%s"}]}' "$S1N" >"$WORK/c-del.json"
	nx 2 plan -f "$WORK/c-del.json" --tenant files
	need "error[P0409] $S1N:" "a delete of a file_content in use"
	say "$OUT" | grep -F 'error[P0409]' | cut -c1-200 | sed 's/^/   /'
	nx any delete file_content "$S1N" --tenant files
	[ "$CODE" != 0 ] && has "error[P0409] $S1N:" || fail "nextgen delete of a file_content: exit $CODE, $OUT"
	nx 0 get file_content "$S1N" --tenant files --field size
	nx 0 status --field last
	[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT"
	say "PASS a person's put or delete of a file_content is refused, P0409 (a put, by plan and apply; a delete of s1's content, by a changes file and by nextgen delete; the index stays $B4)"

	nx 0 status --field undeclared_reads
	[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
	node_down
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""

	step "F1 The store's growth: ten pages of 200 KiB, applied once and restarted twice; and applied three times, each file changed each time"
	# As plans/release-11.md measured it: ten workloads in one tenant, each with one text file of
	# 204800 bytes that does not repeat, each waited for on the fake node; the log's segments and
	# state.db after a clean stop, less the same thirty applies with no file.
	DMAIN=$D AMAIN=$A TOKMAIN=$TOK TOK=$WORK/tokens.base
	conv() { # conv NAME GEN: until NAME converges at generation GEN, in tenant m
		local end=$((SECONDS + 60)) s g
		while :; do
			s=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" view workload "$1" --tenant m --field outcome.state --dir "$D" 2>&1)
			g=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" view workload "$1" --tenant m --field instance.generation --dir "$D" 2>&1)
			[ "$s" = converged ] && [ "$g" = "$2" ] && return 0
			[ "$SECONDS" -ge "$end" ] && fail "page $1 is $s at generation $g after 60 s, want converged at $2"
			sleep 0.2
		done
	}
	measure() { # measure RUN: a fresh store; prints its bytes after a clean stop
		local run=$1 i v
		D=$WORK/m-$run A=$WORK/m-$run.agent
		mkdir -p "$D" "$A"
		start_server
		node_up
		printf '{"changes":[{"op":"put","kind":"tenant","name":"m","fields":{"description":"made by scripts/files.sh"}}]}' >"$WORK/m.json"
		nx 0 apply -f "$WORK/m.json" --tenant root
		for i in 1 2 3 4 5 6 7 8 9 10; do
			for v in 1 2 3; do
				case $run in
				A) py page "page$i" "v$v" >"$WORK/page.json" ;;
				B) py page "page$i" v1 env="$v" >"$WORK/page.json" ;;
				none) py page "page$i" v1 env="$v" nofile >"$WORK/page.json" ;;
				esac
				nx 0 apply -f "$WORK/page.json" --tenant m
				need committed "apply of page$i, $v"
				conv "page$i" "$v"
			done
		done
		[ "$run" = B ] && "$BIN" log read --dir "$D" --from 1 2>/dev/null | py placements page1 >"$WORK/placements.B"
		node_down
		kill -TERM "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
		PID=""
		py storesize "$D" >"$WORK/size.$run"
		say "   run $run: $(cat "$WORK/size.$run") bytes in the log's segments and state.db"
	}
	measure none
	measure B
	measure A
	D=$DMAIN A=$AMAIN
	read -r SN0 SB SA <<EOF
$(cat "$WORK/size.none" "$WORK/size.B" "$WORK/size.A" | tr '\n' ' ')
EOF
	GB=$((SB - SN0)) GA=$((SA - SN0))
	RB=$(python3 -I -c "print('%.2f' % ($GB / 2048000))") RA=$(python3 -I -c "print('%.2f' % ($GA / 6144000))")
	python3 -I -c "import sys; sys.exit(0 if $GB < 4 * 2048000 else 1)" || fail "run B grew the store by $GB bytes, $RB for each byte of content: not under 4"
	say "PASS ten pages of 200 KiB applied once and restarted twice: the store grows by under 4 bytes for each byte of content ($GB bytes for 2048000, $RB; measured at 14 before release 11)"
	python3 -I -c "import sys; sys.exit(0 if $GA < 3.5 * 6144000 else 1)" || fail "run A grew the store by $GA bytes, $RA for each byte declared: not under 3.5"
	say "PASS the same ten pages applied three times, each file changed each time: the store grows by under 3.5 bytes for each byte declared ($GA bytes for 6144000, $RA; measured at 6.0 before release 11)"

	step "F1 A restart of a page writes no file content"
	[ "$(grep -c . "$WORK/placements.B")" = 3 ] || fail "run B's log holds $(grep -c . "$WORK/placements.B") placements of page1, want 3: $(cat "$WORK/placements.B")"
	while read -r g n; do
		[ "$n" -lt 4096 ] || fail "page1's placement at generation $g is an entry of $n bytes, not under 4 KiB"
	done <"$WORK/placements.B"
	say "PASS a restart of a page writes no file content: its placement's entry is under 4 KiB (page1's placements at generations 1 to 3: $(cut -d' ' -f2 "$WORK/placements.B" | tr '\n' ' ')bytes, for its file of 204800)"

	step "F1 A workload carried from release 10 runs and restarts with its inline files; plan says they are inline; a change to one stores them once"
	# Release 10, built from this repository's history (its newest commit; R10_REF a commit;
	# NEXTGEN_R10 a binary), as scripts/release-11-shapes.sh builds it.
	TOP=$(cd "$ROOT/../.." && pwd)
	if [ -n "${NEXTGEN_R10:-}" ]; then
		OLD=$NEXTGEN_R10
	else
		REL=experiments/first-build/internal/release/release.go
		REF=${R10_REF:-}
		if [ -z "$REF" ]; then
			REF=$(cd "$TOP" && git log --reverse --format=%H -S"const Version = 11" -- "$REL" 2>/dev/null | head -1)
			[ -n "$REF" ] && REF="$REF^"
		fi
		[ -n "$REF" ] || fail "release 10's commit is not found in this repository's history; set NEXTGEN_R10 to a release 10 binary"
		mkdir -p "$WORK/r10src"
		(cd "$TOP" && git archive "$REF" experiments/first-build) | tar -x -C "$WORK/r10src" || fail "git archive $REF"
		grep -q '^const Version = 10$' "$WORK/r10src/$REL" || fail "commit $REF is not release 10"
		(cd "$WORK/r10src/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-r10" ./cmd/nextgen) || fail "building release 10 from $REF"
		rm -rf "$WORK/r10src"
		OLD=$WORK/nextgen-r10
		say "release 10: built from commit $(cd "$TOP" && git rev-parse --short "$REF")"
	fi
	NEWBIN=$BIN BIN=$OLD
	D=$WORK/r10 A=$WORK/r10.agent
	mkdir -p "$D" "$A"
	start_server
	node_up
	carried() { # carried GEN: until kept converges at generation GEN in tenant carry
		local end=$((SECONDS + 60)) s g
		while :; do
			s=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" view workload kept --tenant carry --field outcome.state --dir "$D" 2>&1)
			g=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" view workload kept --tenant carry --field instance.generation --dir "$D" 2>&1)
			[ "$s" = converged ] && [ "$g" = "$1" ] && return 0
			[ "$SECONDS" -ge "$end" ] && fail "kept is $s at generation $g after 60 s, want converged at $1"
			sleep 0.2
		done
	}
	printf '{"changes":[{"op":"put","kind":"tenant","name":"carry","fields":{"description":"made by scripts/files.sh"}}]}' >"$WORK/carry.json"
	nx 0 apply -f "$WORK/carry.json" --tenant root
	py kept "one, as release 10 kept it" "two, as release 10 kept it" >"$WORK/kept1.json"
	py expect "$WORK/kept1.json" >"$WORK/expect.kept1"
	nx 0 apply -f "$WORK/kept1.json" --tenant carry
	carried 1
	while read -r p n h; do inlog 20 "$A.out" "file kept/0 generation 1: $p $n bytes sha256 $h"; done <"$WORK/expect.kept1"
	node_down
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
	# The raise, and the node again, of this tree.
	BIN=$NEWBIN
	L0=$(wc -l <"$A.out")
	start_server
	inlog 20 "$D.out" "brings this store forward from cluster version 10"
	node_up
	nx 0 get workload kept --tenant carry --field files
	need '"text":"one, as release 10 kept it"' "kept's files after the raise"
	has '"content"' && fail "kept's files were stored at the raise: $OUT"
	# What the node prints after the raise: each file again, the same bytes.
	while read -r p n h; do
		END=$((SECONDS + 30))
		until tail -n +$((L0 + 1)) "$A.out" | grep -qF "file kept/0 generation 1: $p $n bytes sha256 $h"; do
			[ "$SECONDS" -ge "$END" ] && fail "after the raise the node was not sent $p, $n bytes, sha256 $h: $(tail -n +$((L0 + 1)) "$A.out" | grep '^file kept' | tail -3)"
			sleep 0.2
		done
	done <"$WORK/expect.kept1"
	# A restart by another field: plan says the files are inline, and they stay so.
	py kept "one, as release 10 kept it" "two, as release 10 kept it" 2 >"$WORK/kept2.json"
	nx 0 plan -f "$WORK/kept2.json" --tenant carry
	need "files stored inline since release 10; stored once at their next change" "plan of kept's restart"
	has "file_content" && fail "plan of kept's restart stores a content: $OUT"
	nx 0 apply -f "$WORK/kept2.json" --tenant carry
	carried 2
	while read -r p n h; do inlog 20 "$A.out" "file kept/0 generation 2: $p $n bytes sha256 $h"; done <"$WORK/expect.kept1"
	nx 0 get workload kept --tenant carry --field files
	need '"text":"one, as release 10 kept it"' "kept's files after its restart"
	nx 0 files --tenant carry
	need "tenant root/carry holds 0 contents, 0 bytes" "the carried tenant's contents after the restart"
	# A change to one file stores both once.
	py kept "one, changed under release 11" "two, as release 10 kept it" 2 >"$WORK/kept3.json"
	py expect "$WORK/kept3.json" >"$WORK/expect.kept3"
	nx 0 plan -f "$WORK/kept3.json" --tenant carry
	while read -r p n h; do
		say "$OUT" | grep -F "file $p: " | grep -qF "$h" || fail "plan of kept's change lacks $p's digest $h: $OUT"
		say "$OUT" | grep -F "file $p: " | grep -qF "; stored: new, $n bytes" || fail "plan of kept's change does not store $p: $(say "$OUT" | grep -F "file $p: ")"
	done <"$WORK/expect.kept3"
	nx 0 apply -f "$WORK/kept3.json" --tenant carry
	need "committed" "apply of kept's change"
	carried 3
	while read -r p n h; do inlog 20 "$A.out" "file kept/0 generation 3: $p $n bytes sha256 $h"; done <"$WORK/expect.kept3"
	nx 0 get workload kept --tenant carry --field files
	has '"text"' && fail "kept still holds inline files after its change: $OUT"
	need '"content":"' "kept's files after its change"
	nx 0 files --tenant carry
	need "tenant root/carry holds 2 contents, " "the carried tenant's contents after the change"
	node_down
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
	D=$DMAIN A=$AMAIN TOK=$TOKMAIN
	say "PASS a workload carried from release 10 runs and restarts with its inline files, plan says they are inline, and a change to one stores them once (kept: its two files sent at generation 1 under release 10 and again after the raise, at generation 2 after a restart with the files still inline and no content stored; at generation 3, one file changed, both stored, 2 contents)"

	# ==================================================================================
	# Release 11, F2 (plans/release-11.md, "F2. The control plane's half of protocol 15"): to a
	# session at 15 a stored file travels as its digest and size, and the node asks for each
	# content it lacks; it is answered only when the instance it names is in its own set and
	# was sent that digest. A fresh store with tenant f, and a second fake node, fake-b.
	# ==================================================================================
	step "F2 Twenty-five pages of 200 KiB on one fake node at version 15"
	cp "$WORK/tokens.base" "$WORK/tokens.f2"
	TOK=$WORK/tokens.f2
	"$BIN" token add --file "$TOK" --node fake-b | tail -1 >"$WORK/token.node.b"
	[ -s "$WORK/token.node.b" ] || fail "token add printed no token for fake-b"
	D=$WORK/f2 A=$WORK/f2.a B=$WORK/f2.b
	mkdir -p "$D" "$A" "$B"
	# fake_up NODE DIR TOKENFILE [FLAGS]: a fake node of this tree; its pid in NPID, its lines in DIR.out.
	fake_up() {
		local node=$1 dir=$2 tk=$3
		shift 3
		NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$tk")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$node" --dir "$dir" \
			--time-scale "$SCALE" "$@" >>"$dir.out" 2>&1 &
		NPID=$!
	}
	slog() { cat "$D.out" "$D.err" 2>/dev/null; } # the server's lines
	fv() { nx 0 view workload "$1" --tenant f --field "$2"; say "$OUT"; }
	conv_f() { # conv_f NAME GEN: until NAME converges at generation GEN, in tenant f
		local end=$((SECONDS + 60)) s g
		while :; do
			s=$(fv "$1" outcome.state)
			g=$(fv "$1" instance.generation)
			[ "$s" = converged ] && [ "$g" = "$2" ] && return 0
			[ "$SECONDS" -ge "$end" ] && fail "$1 is $s at generation $g after 60 s, want converged at $2"
			sleep 0.2
		done
	}
	start_server
	fake_up "$NODE" "$A" "$WORK/token.node"
	sessions 1
	printf '{"changes":[{"op":"put","kind":"tenant","name":"f","fields":{"description":"made by scripts/files.sh"}}]}' >"$WORK/f.json"
	nx 0 apply -f "$WORK/f.json" --tenant root
	: >"$WORK/f2.sums" # NAME CONTENT SHA256 BYTES, for each page
	W115=0 L115=0 # applies whose plan warned R0115, and whose plan said a node below 15 may open it
	for i in $(seq 1 25); do
		py page "p$i" v1 >"$WORK/p$i.json"
		# Plan prints the lines under a workload, and apply only the warnings.
		nx 0 plan -f "$WORK/p$i.json" --tenant f
		P=$OUT
		has "frame: a node below protocol 15 is sent each stored file inline" && L115=$((L115 + 1))
		nx 0 apply -f "$WORK/p$i.json" --tenant f
		need committed "apply of p$i"
		case $P$OUT in *"warning[R0115]"*) W115=$((W115 + 1)) ;; esac
		say "p$i $(py cnames "$WORK/p$i.json")" >>"$WORK/f2.sums"
	done
	for i in $(seq 1 25); do conv_f "p$i" 1; done
	while read -r w _ h n; do inlog 30 "$A.out" "file $w/0 generation 1: /etc/page.txt $n bytes sha256 $h mode "; done <"$WORK/f2.sums"
	for i in $(seq 1 25); do
		G=$(fv "p$i" diagnosis.code)
		[ -z "$G" ] || [ "$G" = "-" ] || fail "p$i has diagnosis $G: $(fv "p$i" diagnosis.line)"
	done
	slog | grep -F "were not sent: with them the assignment set" && fail "the server withheld declared files for the frame"
	SET=$(grep '^assignment set version [0-9]*: [0-9]* bytes as sent, 25 declared files, 25 of them by digest$' "$A.out" | tail -1)
	[ -n "$SET" ] || fail "the fake node logged no set of 25 files by digest: $(grep '^assignment set version' "$A.out" | tail -2)"
	SB=$(say "$SET" | sed 's/^assignment set version [0-9]*: \([0-9]*\) bytes.*/\1/')
	[ "$SB" -lt 65536 ] || fail "the set of 25 pages encodes to $SB bytes, not under 64 KiB"
	NF=$(grep -c '^fetched file content sha256 [0-9a-f]*, 204800 bytes$' "$A.out")
	NS=$(slog | grep -c "node $NODE: file content sha256 [0-9a-f]* sent, 204800 bytes, for instance ")
	[ "$NF" = 25 ] && [ "$NS" = 25 ] || fail "the fake node fetched $NF contents and the server sent $NS, want 25 each"
	say "   $SET"
	say "PASS twenty-five pages of 200 KiB run on one fake node at version 15: every file is delivered, no R0115, and the assignment set encodes to under 64 KiB (the set of 25 files by digest is $SB bytes as sent, for 5120000 bytes of content; each page's file printed by the fake node with the size and digest computed here; 25 contents fetched, 25 sent)"

	step "F2 Plan's R0115 warning: none for the twenty-five pages at 15; a line, not a warning, for a node below 15"
	# Plan counts a node's set as a node at 15 is sent it (admission's frameLines): a stored file
	# by its digest. Which protocol a node speaks is its session's, not the store's, so plan
	# cannot tell the node held to 14 of the frame step from this one at 15. Where only the set
	# as a node below 15 is sent it would pass the frame, it says so in a line under the workload.
	[ "$W115" = 0 ] || fail "plan warned R0115 for $W115 of the 25 applies of pages on a node at version 15, where the session opened none and sent every file by digest"
	[ "$L115" -gt 0 ] || fail "no plan of the 25 pages said that a node below protocol 15 would be sent their files inline, past the frame"
	OUT=$(cat "$WORK/cap6.plan")
	has "warning[R0115]" && fail "the plan of the sixth workload at the cap, in the frame step, warns R0115: $OUT"
	need "frame: a node below protocol 15 is sent each stored file inline, as base64: there its files add " "the plan of the sixth workload at the cap, in the frame step"
	need "and on node $NODE they would not fit beside the files there, so R0115 may open on it; plan cannot tell which protocol a node speaks" "the plan of the sixth workload at the cap, in the frame step"
	say "   the 25 pages: no R0115 warning; the line for a node below 15 in $L115 of the 25 plans"
	say "   cap6: $(say "$OUT" | grep -F 'frame: a node below protocol 15' | sed 's/^ *//' | cut -c1-230)"
	say "PASS plan warns of R0115 for no apply of the twenty-five pages on a node at version 15, and for the sixth workload at the cap on a node held to 14 says in a line, not a warning, that a node below 15 is sent its files inline and may open R0115: plan cannot tell a node's protocol, so the pages' plans say the same once those placed would pass the frame inline ($L115 of the 25 plans)"

	step "F2 Each content is sent to the node once, however many sets carry its digest"
	# p1 to p5 restarted twice by another field, and q1, which declares p1's file: each new set
	# carries the same digests again. A set's line is printed when it carries a file, and every
	# set since p1 came carries p1's.
	H1=$(sed -n 's/^p1 [a-z0-9]* \([0-9a-f]*\) .*/\1/p' "$WORK/f2.sums")
	for v in 2 3; do
		for i in 1 2 3 4 5; do
			py page "p$i" v1 env="$v" >"$WORK/p.json"
			nx 0 apply -f "$WORK/p.json" --tenant f
			need committed "restart of p$i"
		done
	done
	sed 's/"name": "p1"/"name": "q1"/' "$WORK/p1.json" >"$WORK/q1.json"
	nx 0 plan -f "$WORK/q1.json" --tenant f
	need "stored: already in this tenant" "the plan of q1"
	nx 0 apply -f "$WORK/q1.json" --tenant f
	need committed "apply of q1"
	for i in 1 2 3 4 5; do conv_f "p$i" 3; done
	conv_f q1 1
	inlog 30 "$A.out" "file q1/0 generation 1: /etc/page.txt 204800 bytes sha256 $H1 mode "
	while read -r w _ h n; do
		case $w in p[1-5]) inlog 30 "$A.out" "file $w/0 generation 3: /etc/page.txt $n bytes sha256 $h mode " ;; esac
	done <"$WORK/f2.sums"
	NSETS=$(grep -c '^assignment set version ' "$A.out")
	[ "$(grep -c "^fetched file content sha256 $H1, " "$A.out")" = 1 ] || fail "the fake node fetched p1's content $(grep -c "^fetched file content sha256 $H1, " "$A.out") times"
	[ "$(slog | grep -c "node $NODE: file content sha256 $H1 sent, ")" = 1 ] || fail "the server sent p1's content $(slog | grep -c "node $NODE: file content sha256 $H1 sent, ") times"
	NF=$(grep -c '^fetched file content sha256 ' "$A.out")
	NS=$(slog | grep -c "node $NODE: file content sha256 [0-9a-f]* sent, ")
	[ "$NF" = 25 ] && [ "$NS" = 25 ] || fail "after the restarts and q1 the fake node fetched $NF contents and the server sent $NS, want 25 each"
	say "PASS the fake node is sent each content once, however many sets carry its digest (p1's content: sent once by the server and fetched once by the fake node, while $NSETS sets carried its digest, through p1 to p5 restarted twice and q1, which declares p1's file; 25 contents sent in all, for 26 workloads and 36 instance generations)"

	step "F2 A node that asks for a digest no instance in its set uses is answered with an error and no bytes"
	# other, in the same tenant, runs on fake-b alone; then fake-a, its set without other, asks
	# for other's content as its own instance p1/0.
	node_down
	sessions 0
	fake_up fake-b "$B" "$WORK/token.node.b"
	sessions 1
	py page other v1 >"$WORK/other.json"
	OH=$(py cnames "$WORK/other.json" | cut -d' ' -f2)
	nx 0 apply -f "$WORK/other.json" --tenant f
	need committed "apply of other"
	conv_f other 1
	[ "$(fv other instance.node)" = fake-b ] || fail "other is placed on $(fv other instance.node), want fake-b"
	inlog 30 "$B.out" "file other/0 generation 1: /etc/page.txt 204800 bytes sha256 $OH mode "
	node_down
	sessions 0
	S0=$(slog | wc -l)
	L0=$(wc -l <"$A.out")
	fake_up "$NODE" "$A" "$WORK/token.node" --test-ask "$OH"
	sessions 1
	inlog 30 "$A.out" "test ask: content sha256 $OH: "
	ASK=$(tail -n +$((L0 + 1)) "$A.out" | grep "^test ask: content sha256 $OH: " | tail -1)
	AS=$(tail -n +$((L0 + 1)) "$A.out" | grep "^test ask: content sha256 $OH, as instance " | tail -1)
	case $ASK in "test ask: content sha256 $OH: refused, 0 bytes: no instance of this node's assignment set is sent content sha256 $OH as instance "*) ;;
	*) fail "fake-a's ask for other's content was answered: $ASK" ;; esac
	SL=$(slog | tail -n +$((S0 + 1)) | grep -F "node $NODE: file request refused: content sha256 $OH for instance " | tail -1)
	[ -n "$SL" ] || fail "the server's log does not name $NODE's refused request: $(slog | tail -n +$((S0 + 1)) | grep -F 'file request' | tail -2)"
	tail -n +$((L0 + 1)) "$A.out" | grep -F "fetched file content sha256 $OH" && fail "fake-a holds other's content"
	say "   fake-a: $AS"
	say "   fake-a: $(say "$ASK" | cut -c1-200)"
	say "   server: $(say "$SL" | sed 's/.*\(node '"$NODE"': \)/\1/' | cut -c1-200)"
	say "PASS a node that asks for a digest no instance in its set uses is answered with an error and no bytes, and the server's log names the node (fake-a asked as its own instance p1/0 for the content of other, which runs on fake-b in the same tenant)"

	step "F2 A restore order carries the root key's identifier"
	# A volume made from its newest backup, and a workload on it: the order goes to fake-a
	# with the volume. The fake node has no target, so the restore fails and is ordered again.
	printf 'nextgen' >"$WORK/cred.user"
	printf 'not-a-real-password' >"$WORK/cred.pass"
	nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
	rm -f "$WORK/cred.user" "$WORK/cred.pass"
	printf '{"changes":[{"op":"put","kind":"backup_target","name":"default","fields":{"address":"https://backup.example.com/nextgen","credential":"backup-target"}}]}' >"$WORK/target.json"
	nx 0 apply -f "$WORK/target.json" --tenant root
	printf '{"changes":[{"op":"put","kind":"volume","name":"late","fields":{"class":"pinned","size":"1Gi","from_backup":"newest"}},{"op":"put","kind":"workload","name":"late","fields":{"image":"docker.io/library/busybox:1.37","mounts":[{"volume":"late","path":"/late"}]}}]}' >"$WORK/late.json"
	nx 0 apply -f "$WORK/late.json" --tenant f --no-wait
	nx 0 get volume late --tenant f --field id
	LID=$OUT
	inlog 30 "$A/orders" "restore f/late run $LID backup newest "
	RL=$(grep -F "restore f/late run $LID backup newest " "$A/orders" | head -1)
	"$BIN" backup key check --secret-key "$D.secrets.key" --tenant f --volume late >"$WORK/keycheck" 2>&1 || fail "backup key check: $(cat "$WORK/keycheck")"
	ROOTKEY=$(awk '$1 == "key" { print $2 }' "$WORK/keycheck")
	[ -n "$ROOTKEY" ] || fail "backup key check printed no key line: $(cat "$WORK/keycheck")"
	[ "${RL##* key_id }" = "$ROOTKEY" ] || fail "the restore order's key_id is ${RL##* key_id }, want the root key's $ROOTKEY: $RL"
	# The same order to the node held to 14 names none.
	node_down
	sessions 0
	O0=$(wc -l <"$A/orders")
	fake_up "$NODE" "$A" "$WORK/token.node" --protocol 10-14
	sessions 1
	END=$((SECONDS + 30))
	until tail -n +$((O0 + 1)) "$A/orders" | grep -qF "restore f/late run $LID backup newest "; do
		[ "$SECONDS" -ge "$END" ] && fail "the node held to 14 noted no restore order of late after 30 s: $(tail -2 "$A/orders")"
		sleep 0.2
	done
	RL14=$(tail -n +$((O0 + 1)) "$A/orders" | grep -F "restore f/late run $LID backup newest " | head -1)
	[ "${RL14##* key_id }" = none ] || fail "the restore order to the node held to 14 names key_id ${RL14##* key_id }: $RL14"
	say "   at 15: ${RL%% repository *} ... key_id ${RL##* key_id }"
	say "   at 14: ${RL14%% repository *} ... key_id ${RL14##* key_id }"
	say "PASS a restore order carries the root key's identifier (late's order to fake-a at 15 names key_id $ROOTKEY, the root key's as backup key check gives it; the same order to fake-a held to 14 names none)"
	nx 0 status --field undeclared_reads
	[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
	node_down
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
	D=$DMAIN A=$AMAIN TOK=$TOKMAIN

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
	# Release 11 (F3): the agent speaks protocol 15, so every stored file comes by digest.
	inlog 30 "$A.out" "welcomed "
	grep '^welcomed ' "$A.out" | tail -1 | grep -q ', protocol 15$' || fail "the agent's session is not at protocol 15: $(grep '^welcomed ' "$A.out" | tail -1)"
	say "agent: $(grep '^welcomed ' "$A.out" | tail -1)"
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

	step "F3 A content whose bytes do not match its digest is not written, and the instance does not start"
	# The agent's test hook (NEXTGEN_TEST_FILE_LIE, under NEXTGEN_TEST_HOOKS=1) changes the first
	# byte of the content $WORK/lie names as it comes: a control plane that sends other bytes of
	# the same size. The server sends the true bytes; the agent must check them and keep nothing.
	LT="the bytes of lie.conf, run $$"
	LH=$(printf '%s\n' "$LT" | sha256sum | cut -c1-64)
	printf '%s\n' "$LH" >"$WORK/lie"
	# The F3 steps' workloads declare no port: the image's own config listens on IPv4 only, so a
	# declared port would never be ready (R0110) and the workload never converged.
	printf '{"changes":[{"op":"put","kind":"workload","name":"lie","fields":{"image":"%s","memory":"128Mi","files":[{"path":"/etc/lie.conf","text":"%s\\n"}]}}]}' "$IMAGE" "$LT" >"$WORK/lie.json"
	L0=$(wc -l <"$A.out")
	apply_ok "$WORK/lie.json"
	END=$((SECONDS + 120))
	while :; do
		DG=$(vf lie diagnosis.code)
		[ "$DG" = R0114 ] && break
		# A sandbox that answers exec is an instance that started (instance.state is the
		# placement's, never "running").
		if GOT=$(rx "$(eidof lie)" sha256sum /etc/lie.conf 2>/dev/null); then
			fail "lie started with /etc/lie.conf of sha256 ${GOT:0:64}, where the set says $LH: the instance starts with the wrong file"
		fi
		[ "$SECONDS" -ge "$END" ] && fail "lie has no R0114 after 120 s: $(nx any view workload lie --tenant files; say "$OUT" | head -12)"
		sleep 0.3
	done
	# Every check below runs with the hook still on, so no later generation can keep the bytes.
	DL=$(vf lie diagnosis.line)
	case $DL in *"could not deliver its file /etc/lie.conf"*) ;; *) fail "R0114 does not name /etc/lie.conf: $DL" ;; esac
	nx 0 view workload lie --tenant files
	need "the node said: the bytes the control plane sent for content sha256 $LH do not match it" "the view of lie"
	LW=$(say "$OUT" | grep -o 'the node said: .*' | head -1)
	tail -n +$((L0 + 1)) "$A.out" | grep -q "^test hook: content sha256 $LH came with its first byte changed" || fail "the agent's test hook did not change the content: $(tail -n +$((L0 + 1)) "$A.out" | grep -F "$LH" | head -3)"
	SL=$(cat "$D.out" "$D.err" 2>/dev/null | grep -F "node $NODE: file content sha256 $LH sent, " | head -1)
	[ -n "$SL" ] || fail "the server's log has no line of sending lie's content"
	[ -e "$A/file-contents/root.files/$LH" ] && fail "the node keeps a copy of content $LH after the bytes did not match it"
	F=$(grep -rlF "he bytes of lie.conf, run $$" "$A/file-contents" "$A/exec" 2>/dev/null | head -3)
	[ -z "$F" ] || fail "lie's bytes, true or changed, are on the node: $F"
	IL=$(vf lie instance.id)
	P=$(pgrep -af "$IL" | grep -E 'nextgen supervise|runsc' | grep -v pgrep)
	[ -z "$P" ] || fail "lie's instance has a supervisor or a sandbox on the node: $(say "$P" | head -2 | cut -c1-200)"
	rm -f "$WORK/lie" # the next answer is the true one
	say "   server: $(say "$SL" | sed 's/.*\(node '"$NODE"': \)/\1/' | cut -c1-160)"
	say "   view: $(say "$LW" | cut -c1-240)"
	say "   no copy of $LH on the node, no file under the agent's directory holds lie's bytes, and lie's instance has no supervisor or sandbox"
	# With the hook off, the instance controller's next generation is sent the true bytes.
	waitv 120 lie outcome.state converged
	GOT=$(rx "$(eidof lie)" sha256sum /etc/lie.conf | cut -c1-64)
	[ "$GOT" = "$LH" ] || fail "with the hook off, lie's /etc/lie.conf has sha256 $GOT, want $LH"
	[ "$(stat -c '%a %u' "$A/file-contents/root.files/$LH")" = "400 0" ] || fail "the node's copy of $LH is not 0400 and root's: $(stat -c '%a %u' "$A/file-contents/root.files/$LH")"
	say "   with the hook off: the next generation is sent the true bytes, keeps them (0400, root's) and starts with them (sha256 ${LH:0:16}... in the sandbox)"
	printf '{"changes":[{"op":"delete","kind":"workload","name":"lie"}]}' >"$WORK/lie-del.json"
	apply_ok "$WORK/lie-del.json"
	say "PASS a content whose bytes do not match its digest is not written, and the instance does not start (R0114, the node's words)"

	step "F3 A refused request fails nothing: the content is asked for again under the next set"
	# The control plane refuses a request, with an error and no bytes, when the set it was made
	# under is no longer its last (a content retired, an instance moved). The agent's test hook
	# NEXTGEN_TEST_FILE_ASK_AS names another instance of the set in the request for the content
	# $WORK/askas names, so the server refuses it as it would then. Nothing fails; the next set
	# (here: another workload placed) asks again as the right instance, and the instance starts.
	QT="a file asked for as the wrong instance, run $$"
	QH=$(printf '%s\n' "$QT" | sha256sum | cut -c1-64)
	printf '%s\n' "$QH" >"$WORK/askas"
	printf '{"changes":[{"op":"put","kind":"workload","name":"later","fields":{"image":"%s","memory":"128Mi","files":[{"path":"/etc/later.conf","text":"%s\\n"}]}}]}' "$IMAGE" "$QT" >"$WORK/later.json"
	L0=$(wc -l <"$A.out")
	apply_ok "$WORK/later.json"
	inlog 60 "$A.out" "file content sha256 $QH of tenant root/files: refused ("
	RL=$(tail -n +$((L0 + 1)) "$A.out" | grep "^file content sha256 $QH of tenant root/files: refused (" | head -1)
	case $RL in *"a newer set is coming"*) ;; *) fail "the agent took the refusal otherwise: $RL" ;; esac
	sleep 3
	QD=$(vf later diagnosis.code) QS=$(vf later instance.state)
	[ "$QD" = R0114 ] && fail "R0114 opened on later after a refused request"
	rx "$(eidof later)" true >/dev/null 2>&1 && fail "later is running without its file"
	tail -n +$((L0 + 1)) "$A.out" | grep -q "^failed .*file /etc/later.conf" && fail "the agent failed later's execution: $(tail -n +$((L0 + 1)) "$A.out" | grep '^failed ' | head -1)"
	say "   agent: $(say "$RL" | cut -c1-230)"
	say "   3 s on: later is $QS, diagnosis ${QD:-none}; no execution failed"
	rm -f "$WORK/askas"
	printf '{"changes":[{"op":"put","kind":"workload","name":"nudge","fields":{"image":"%s","memory":"128Mi"}}]}' "$IMAGE" >"$WORK/nudge.json"
	apply_ok "$WORK/nudge.json"
	waitv 120 later outcome.state converged
	[ "$(rx "$(eidof later)" sha256sum /etc/later.conf | cut -c1-64)" = "$QH" ] || fail "later's /etc/later.conf in the sandbox does not have the declared digest"
	[ "$(tail -n +$((L0 + 1)) "$A.out" | grep -c "^file content sha256 $QH of tenant root/files: fetched, ")" = 1 ] || fail "later's content was not fetched once after the refusal"
	printf '{"changes":[{"op":"delete","kind":"workload","name":"later"},{"op":"delete","kind":"workload","name":"nudge"}]}' >"$WORK/later-del.json"
	apply_ok "$WORK/later-del.json"
	say "   after the next set: asked again as later's own instance, fetched once, and later started with it"
	say "ok a refused request fails nothing: the content is asked for again under the next set"

	step "F3 The node's copies of a deleted workload's files are removed"
	G1="one file only gone declares, run $$" G2="another file only gone declares, run $$"
	GH1=$(printf '%s\n' "$G1" | sha256sum | cut -c1-64)
	GH2=$(printf '%s\n' "$G2" | sha256sum | cut -c1-64)
	printf '{"changes":[{"op":"put","kind":"workload","name":"gone","fields":{"image":"%s","memory":"128Mi","files":[{"path":"/etc/gone/one.conf","text":"%s\\n"},{"path":"/etc/gone/two.conf","text":"%s\\n"}]}}]}' "$IMAGE" "$G1" "$G2" >"$WORK/gone.json"
	apply_ok "$WORK/gone.json"
	waitv 120 gone outcome.state converged
	EG=$(eidof gone)
	[ "$(rx "$EG" sha256sum /etc/gone/one.conf | cut -c1-64) $(rx "$EG" sha256sum /etc/gone/two.conf | cut -c1-64)" = "$GH1 $GH2" ] || fail "gone's files in the sandbox do not have the declared digests"
	for h in "$GH1" "$GH2"; do
		[ "$(stat -c '%a %u' "$A/file-contents/root.files/$h" 2>&1)" = "400 0" ] || fail "the node's copy of $h is not there, 0400 and root's: $(stat -c '%a %u' "$A/file-contents/root.files/$h" 2>&1)"
	done
	# A set that drops one of the running instance's files: the change restarts gone at a new
	# generation; the running one keeps its own copies until it ends, and nothing fails.
	L0=$(wc -l <"$A.out")
	GG=$(vf gone instance.generation)
	printf '{"changes":[{"op":"put","kind":"workload","name":"gone","fields":{"image":"%s","memory":"128Mi","files":[{"path":"/etc/gone/one.conf","text":"%s\\n"}]}}]}' "$IMAGE" "$G1" >"$WORK/gone1.json"
	apply_ok "$WORK/gone1.json"
	waitv 120 gone instance.generation $((GG + 1))
	waitv 120 gone outcome.state converged
	END=$((SECONDS + 30))
	while [ -e "$A/file-contents/root.files/$GH2" ]; do
		[ "$SECONDS" -ge "$END" ] && fail "the node still holds two.conf's copy 30 s after the set dropped it"
		sleep 0.3
	done
	[ -e "$A/file-contents/root.files/$GH1" ] || fail "one.conf's copy left the node while gone still declares it"
	tail -n +$((L0 + 1)) "$A.out" | grep -E "^failed $EG|^file content sha256 $GH1 .*: asked" && fail "the change failed the running generation, or asked again for one.conf"
	[ -e "$A/exec/$EG/files" ] && fail "the ended generation $EG still has its files directory"
	say "   two.conf dropped: generation $GG ran until $((GG + 1)) replaced it, and did not fail; two.conf's copy removed, one.conf's kept and not asked for again"
	L0=$(wc -l <"$A.out")
	printf '{"changes":[{"op":"delete","kind":"workload","name":"gone"}]}' >"$WORK/gone-del.json"
	apply_ok "$WORK/gone-del.json"
	END=$((SECONDS + 60))
	while [ -e "$A/file-contents/root.files/$GH1" ]; do
		[ "$SECONDS" -ge "$END" ] && fail "the node still holds a copy of gone's file 60 s after its delete"
		sleep 0.3
	done
	tail -n +$((L0 + 1)) "$A.out" | grep -q "^file content sha256 $GH1 of tenant root/files: removed from the node's copy" || fail "the agent did not log the removal of $GH1"
	while read -r p n h; do
		[ -e "$A/file-contents/root.files/$h" ] || fail "web's $p ($h) left the node's copy when gone was deleted"
	done <"$WORK/expect"
	say "   gone's last content is removed after its delete; web's $(wc -l <"$WORK/expect" | tr -d ' ') stay"
	say "PASS the node's copies of a deleted workload's files are removed"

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
	AL0=$(wc -l <"$A.out")
	SL0=$(cat "$D.out" "$D.err" 2>/dev/null | wc -l)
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

	step "F3 An instance restarted with the control plane stopped starts from the node's copy"
	# The control plane and the agent were stopped across the reboot; the instance placed again
	# after it is sent its files by digest, and the agent asks for none: every byte comes from
	# the node's copy, which the reboot kept.
	A1=$(tail -n +$((AL0 + 1)) "$A.out" | grep -c '^file content sha256 .*: asked, ')
	S1=$(cat "$D.out" "$D.err" 2>/dev/null | tail -n +$((SL0 + 1)) | grep -c "node $NODE: file content sha256 [0-9a-f]* sent, ")
	[ "$A1" = 0 ] && [ "$S1" = 0 ] || fail "after the reboot the agent asked for $A1 contents and the server sent $S1, want none: $(tail -n +$((AL0 + 1)) "$A.out" | grep '^file content sha256 ' | head -3)"
	while read -r p n h; do
		C=$A/file-contents/root.files/$h
		[ "$(sha256sum "$C" 2>/dev/null | cut -c1-64)" = "$h" ] || fail "the node's copy of $p ($h) is not there after the reboot, or does not match"
	done <"$WORK/expect"
	C=$(rx "$E3" cat /etc/nginx/conf.d/default.conf | sha256sum | cut -c1-64)
	[ "$C" = "$(grep '/default.conf ' "$WORK/expect" | cut -d' ' -f3)" ] || fail "the config in the sandbox has sha256 $C, not the declared one"
	say "   generation $((G0 + 1)) ($E3): $(wc -l <"$WORK/expect" | tr -d ' ') files by digest, none asked for, none sent; each served or read in the sandbox with its digest"
	say "PASS an instance restarted with the control plane stopped starts from the node's copy"

	step "F3 R0112 names the cluster's key by the identifier the order gave"
	# A repository at the target, made with another password, where the control plane names
	# root/files' volume wk: the restore order for wk carries the root key's identifier (protocol
	# 15), and the agent's line names it beside the repository key's.
	for t in restic lvcreate losetup openssl; do command -v $t >/dev/null 2>&1 || fail "this step needs $t on the machine (restic, lvm2, openssl)"; done
	RS_VER=0.15.0
	RS_SHA_amd64=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007
	RS_SHA_arm64=1ed250ee1cc6229ca0d22085616292233d9714d4820bf5e4c37e1b29fc4de8ea
	case $(uname -m) in x86_64) RA=amd64 ;; aarch64) RA=arm64 ;; *) fail "no rest-server for $(uname -m)" ;; esac
	eval "want=\$RS_SHA_$RA"
	mkdir -p "$WORK/rs"
	curl -fsSL -o "$WORK/rs.tgz" "https://github.com/restic/rest-server/releases/download/v$RS_VER/rest-server_${RS_VER}_linux_$RA.tar.gz" || fail "downloading rest-server $RS_VER"
	[ "$(sha256sum "$WORK/rs.tgz" | cut -c1-64)" = "$want" ] || fail "rest-server $RS_VER's tarball does not have the pinned SHA-256"
	tar -xzf "$WORK/rs.tgz" -C "$WORK/rs" && install -m 755 "$WORK/rs/rest-server_${RS_VER}_linux_$RA/rest-server" "$WORK/rs/rest-server" || fail "unpacking rest-server"
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=files-target \
		-addext subjectAltName=IP:127.0.0.1 -keyout "$WORK/rs.key" -out "$WORK/rs.crt" >"$WORK/openssl.out" 2>&1 || fail "the target's certificate: $(tail -2 "$WORK/openssl.out")"
	RPORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
	mkdir -p "$WORK/target"
	"$WORK/rs/rest-server" --listen "127.0.0.1:$RPORT" --path "$WORK/target" --no-auth --tls --tls-cert "$WORK/rs.crt" --tls-key "$WORK/rs.key" >"$WORK/rest-server.log" 2>&1 &
	RSPID=$!
	RBASE=https://127.0.0.1:$RPORT/files
	sleep 1
	kill -0 "$RSPID" 2>/dev/null || fail "rest-server exited: $(tail -2 "$WORK/rest-server.log")"
	RESTIC_PASSWORD="another key, run $$" restic --no-cache -r "rest:$RBASE/root.files.wk" --cacert "$WORK/rs.crt" init >"$WORK/restic-init.out" 2>&1 || fail "restic init: $(tail -2 "$WORK/restic-init.out")"
	truncate -s 512M "$WORK/vg.img" && LOOP=$(losetup --show -f "$WORK/vg.img") || fail "making a loop device"
	printf '%s\n' "$LOOP" >"$WORK/loop"
	printf '%s\n' ngfilessh >"$WORK/vg"
	pvcreate -qq "$LOOP" && vgcreate -qq ngfilessh "$LOOP" || fail "making the volume group on $LOOP"
	node_down
	node_up --volume-group ngfilessh
	sessions 1
	printf 'nextgen' >"$WORK/cred.user"
	printf 'not-used-by-the-target' >"$WORK/cred.pass"
	nx 0 secret set backup-target "username=@$WORK/cred.user" "password=@$WORK/cred.pass" --tenant root
	rm -f "$WORK/cred.user" "$WORK/cred.pass"
	python3 -I - "$RBASE" "$WORK/rs.crt" >"$WORK/target.json" <<'PY' || fail "writing the target's changeset"
import json, sys
print(json.dumps({"changes": [{"op": "put", "kind": "backup_target", "name": "default",
    "fields": {"address": sys.argv[1], "credential": "backup-target", "ca": open(sys.argv[2]).read()}}]}))
PY
	nx 0 apply -f "$WORK/target.json" --tenant root
	"$BIN" backup key check --secret-key "$D.secrets.key" --tenant root/files --volume wk >"$WORK/keycheck" 2>&1 || fail "backup key check: $(cat "$WORK/keycheck")"
	ROOTKEY=$(sed -n 's/^key \([0-9a-f]*\)$/\1/p' "$WORK/keycheck")
	WKID=$(sed -n 's/^repository key \([0-9a-f]*\) .*/\1/p' "$WORK/keycheck")
	[ -n "$ROOTKEY" ] && [ -n "$WKID" ] || fail "backup key check named no key: $(cat "$WORK/keycheck")"
	printf '{"changes":[{"op":"put","kind":"volume","name":"wk","fields":{"class":"pinned","size":"256Mi","from_backup":"newest"}},{"op":"put","kind":"workload","name":"wk","fields":{"image":"%s","memory":"64Mi","mounts":[{"volume":"wk","path":"/data"}]}}]}' "$IMAGE" >"$WORK/wk.json"
	apply_ok "$WORK/wk.json"
	nx 0 get volume wk --tenant files --field id
	VK=$OUT
	END=$((SECONDS + 120))
	while :; do
		nx 0 view workload wk --tenant files
		has R0112 && has "do not open under this cluster's key (identifier $WKID), derived from the root key $ROOTKEY" && break
		[ "$SECONDS" -ge "$END" ] && fail "no R0112 naming the root key $ROOTKEY on wk within 120 s: $OUT"
		sleep 1
	done
	KL=$(say "$OUT" | grep -o 'the node said: .*' | head -1)
	lvs "ngfilessh/ngv-$VK" >/dev/null 2>&1 && fail "a logical volume ngv-$VK was made under a key that does not open the backups"
	IK=$(vf wk instance.id)
	P=$(pgrep -af "$IK" | grep -E 'nextgen supervise|runsc' | grep -v pgrep)
	[ -z "$P" ] || fail "wk's instance has a supervisor or a sandbox: $(say "$P" | head -1 | cut -c1-200)"
	say "   $(say "$KL" | cut -c1-300)"
	say "   backup key check: key $ROOTKEY; repository key $WKID for wk; no logical volume made, wk not started"
	printf '{"changes":[{"op":"delete","kind":"workload","name":"wk"},{"op":"delete","kind":"volume","name":"wk"}]}' >"$WORK/wk-del.json"
	apply_ok "$WORK/wk-del.json"
	kill -TERM "$RSPID" 2>/dev/null
	say "PASS R0112 names the cluster's key by the identifier the order gave"

	step "F3 Each file fetched once, written where only root reaches"
	# Over the whole run, both boots: every session at 15; no content fetched while the node
	# held it (a second fetch only after a set dropped every user and it was removed); every
	# content the server sent is one the agent kept, refused for its bytes, or dropped unused.
	NB=$(grep '^welcomed ' "$A.out" | grep -vc ', protocol 15$')
	[ "$NB" = 0 ] || fail "$NB of the agent's sessions were not at protocol 15: $(grep '^welcomed ' "$A.out" | grep -v ', protocol 15$' | head -2)"
	NW=$(grep -c '^welcomed ' "$A.out")
	python3 -I - "$A.out" >"$WORK/fetches" <<'PY' || fail "a content was fetched while the node held it: $(cat "$WORK/fetches")"
import re, sys
held, n, again, bad, keys = {}, 0, 0, [], set()
pat = re.compile(r"^(?:file|the node's copy of) content sha256 ([0-9a-f]{64}) of tenant (\S+?):? (fetched, \d+ bytes, checked and kept|removed from the node's copy|did not match it)")
for l in open(sys.argv[1]):
    m = pat.match(l)
    if not m:
        continue
    k = (m.group(2), m.group(1))
    if m.group(3).startswith("fetched"):
        n += 1
        if held.get(k):
            bad.append(k)
        elif k in keys:
            again += 1
        held[k] = True
        keys.add(k)
    else:
        held[k] = False
if bad:
    print("fetched while held:", bad[:3])
    sys.exit(1)
print(n, len(keys), again)
PY
	read -r NF NK NA <"$WORK/fetches"
	NM=$(grep -c ': not kept: the bytes the control plane sent ' "$A.out")
	NU=$(grep -c ': fetched, [0-9]* bytes, and not kept: ' "$A.out")
	NS=$(cat "$D.out" "$D.err" 2>/dev/null | grep -c "node $NODE: file content sha256 [0-9a-f]* sent, ")
	[ "$NS" = $((NF + NM + NU)) ] || fail "the server sent $NS contents; the agent kept $NF, refused $NM for their bytes and dropped $NU"
	[ "$NF" -gt 0 ] || fail "the agent fetched no content"
	[ "$(stat -c '%a %u' "$A/file-contents")" = "700 0" ] && [ "$(stat -c '%a %u' "$A/file-contents/root.files")" = "700 0" ] || fail "the node's copy is not in folders of 0700 of root's: $(stat -c '%n %a %u' "$A/file-contents" "$A/file-contents/root.files")"
	for c in "$A"/file-contents/root.files/*; do
		[ "$(stat -c '%a %u' "$c")" = "400 0" ] || fail "$(basename "$c") is not 0400 and root's"
		[ "$(sha256sum "$c" | cut -c1-64)" = "$(basename "$c")" ] || fail "the node's copy $(basename "$c") does not match its name"
	done
	say "   $NW sessions, all at 15; $NF contents fetched and kept for $NK distinct, $NA of them again after a set dropped every user and the copy was removed; $NM refused for their bytes, $NU dropped unused; the server sent $NS"
	say "   the node's copy: $(ls "$A/file-contents" | tr '\n' ' ')with $(ls "$A/file-contents/root.files" | wc -l | tr -d ' ') contents in root.files, folders 0700 and contents 0400, root's, each matching its name; the bind read-only is 1.2.5's"
	say "PASS the real steps of files.sh pass on an agent at version 15: each file fetched once, written where only root reaches, bound read-only"
	nx 0 status --field undeclared_reads
	[ "$OUT" = 0 ] || fail "undeclared reads: $OUT"
	PASSED=1
	exit 0
fi
