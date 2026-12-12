#!/usr/bin/env bash
# unpack-digest.sh: the image unpacked is the image the pull returned, by digest
# (plans/home-cluster.md, "Build log: the unpack is bound to the pulled digest"). The node agent
# unpacks the manifest digest its pull returned, from a layout made for that unpack, after
# hashing the manifest, its config and every layer; it refuses when the cache's name for the
# reference no longer holds that digest, or when the cache holds another image under a
# reference by digest, and nothing runs. A refusal is R0109 with both digests in the node's
# words. Shown on a real node, every image in the run's own cache under one repository,
# nextgen.invalid/digest, each with a file /mark that says which image it is:
#   DG.1  the cache's name for the reference pointed at image B between the pull of A and its
#         unpack (a test hook holds the start in that gap): refused, both digests; nothing runs.
#   DG.2  the same before a start, so the pull is skipped: refused, both digests; nothing runs.
#   DG.3  two workloads naming the repository with digests A and B run their own image, at
#         once: each reads its own /mark and reports its own digest.
#   DG.4  one byte of a layer flipped in the cache (in the gzip header, so the layer still
#         decompresses to the same files), and one digit of a config: each refused, both
#         digests; nothing runs.
#   DG.5  the zstd path: two images with zstd layers run, each from its gzip copy; one copy
#         swapped for the other's is not used, and the image runs its own files; a zstd layer
#         flipped in the cache is refused while its copy is still whole.
#   DG.6  busybox 1.37 named by its index's digest is pulled from the registry and runs the
#         manifest the index lists for this machine, again with the pull skipped. Docker Hub
#         refusing the pull is a SKIP for this step alone.
# A cache an agent before the declared digest was checked filled (release 8) holds, under a
# reference to an index by digest, the manifest skopeo chose and no index. The cache cannot vouch
# for it, so that is a miss and the agent pulls again (plans/home-cluster.md, "Build log: a cache
# that cannot vouch is a miss"):
#   U.a   busybox's manifest under its index's digest and no index: the instance starts after one
#         more pull, the agent says why it pulled again, and the cache then holds the index.
#   U.b   the same with the registry unreachable: the start fails and says both (the cache cannot
#         vouch, the pull failed), the cache is left as it was, and with the registry back the
#         next start succeeds. U.a and U.b are SKIPPED with DG.6.
#   U.c   an index in the cache that does not list the manifest under its name: still refused
#         (R0109), and nothing is unpacked.
#
#   . ../local.env; scripts/unpack-digest.sh       # on the laptop: build, then run inside STAGE4_VM
#   DIGEST_SSH=HOST [DIGEST_SSH_CONFIG=FILE] scripts/unpack-digest.sh   # or on a machine over ssh
#   DIGEST_REQUIRE=1 scripts/unpack-digest.sh      # a missing machine is a failure, not a SKIP
#
# With DIGEST_SSH naming a machine (root or passwordless sudo, Linux with runsc, skopeo, umoci,
# python3 and flock), it copies the binary and itself to /var/tmp/nextgen-digest there and runs
# inside as root, as scripts/zstd-image.sh does; the folder is removed after a pass and kept after
# a failure. DIGEST_SSH_CONFIG is an ssh configuration file to read for that host.
#
# On the laptop it runs the image package's tests, builds the Linux binary for the machine's
# architecture (or takes NEXTGEN_LINUX_BIN) and runs itself inside the test VM named by
# STAGE4_VM, as root, as scripts/no-root.sh does. With no `orb`, no STAGE4_VM, or a missing or
# stopped machine, it prints SKIP and exits 0 (1 with DIGEST_REQUIRE=1). It never creates,
# starts or stops a machine. Inside, the images are made in the run's own cache from busybox
# 1.37 (from the machine's shared cache, read only, else from Docker Hub or mirror.gcr.io) with
# umoci and skopeo, under nextgen.invalid names, which the agent finds in its cache and never
# pulls. The work folder is removed after a pass and kept after a failure. It refuses where a
# nextgen server or agent already runs, or on a machine marked live (/etc/nextgen/live).
#
# What it relies on from nextgen: `view workload NAME --field` outcome.state, ready,
# diagnosis.code, image_digest; `view workload`; `logs workload`; the agent's log DIR/log;
# runsc's root /run/nextgen/runsc; a supervisor's command line `nextgen supervise DIR/exec/ID`;
# namespaces `ng-...`; the test hook NEXTGEN_TEST_HOLD_UNPACK (with NEXTGEN_TEST_HOOKS=1); the
# cache's folders gzip/ and unpack/; the agent's output line "... pulled it again ..."; the agent
# finding skopeo on its PATH, which U.b puts a wrapper ahead of to send it through a proxy that
# nothing serves.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUSYBOX=docker.io/library/busybox:1.37
# busybox 1.37's index on Docker Hub, by digest: a list of one manifest for each platform.
BUSYBOX_INDEX=sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
SHARED_CACHE=/var/tmp/nextgen-images
REPO=nextgen.invalid/digest
say() { printf '%s\n' "$*"; }
skip() {
	say "SKIP unpack-digest: $*"
	[ "${DIGEST_REQUIRE:-0}" = 1 ] && exit 1
	exit 0
}

if [ "${DIGEST_INSIDE:-0}" != 1 ]; then
	(cd "$ROOT" && nice -n 19 go test -p 2 -count=1 ./internal/agent/image/) || { say "FAIL: go test ./internal/agent/image/" >&2; exit 1; }
	say "PASS image the unpack is bound to the pulled digest, and refuses a blob that does not hash to its digest (go test ./internal/agent/image/)"
	if [ -n "${DIGEST_SSH:-}" ]; then
		H=$DIGEST_SSH RD=/var/tmp/nextgen-digest
		SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8)
		[ -n "${DIGEST_SSH_CONFIG:-}" ] && SSHO=(-F "$DIGEST_SSH_CONFIG" "${SSHO[@]}")
		SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
		case $(ssh "${SSHO[@]}" "$H" uname -m) in
		aarch64 | arm64) ARCH=arm64 ;;
		x86_64 | amd64) ARCH=amd64 ;;
		*) say "FAIL: the machine does not answer ssh, or is neither arm64 nor amd64" >&2; exit 1 ;;
		esac
		BINL=${NEXTGEN_LINUX_BIN:-}
		if [ -z "$BINL" ]; then
			BINL=$ROOT/bin/nextgen-digest-linux-$ARCH
			(cd "$ROOT" && GOOS=linux go vet ./internal/agent/... &&
				GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go vet or go build" >&2; exit 1; }
		fi
		ssh "${SSHO[@]}" "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chown -R \$(id -u) $RD" &&
			ssh "${SSHO[@]}" "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
			ssh "${SSHO[@]}" "$H" "cat > $RD/unpack-digest.sh" <"$ROOT/scripts/unpack-digest.sh" || { say "FAIL: copying to the machine" >&2; exit 1; }
		[ -z "${NEXTGEN_LINUX_BIN:-}" ] && rm -f "$BINL"
		say "running on the machine over ssh ($ARCH)"
		ssh "${SSHO[@]}" "$H" "$SU timeout 1200 \$S env DIGEST_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD bash $RD/unpack-digest.sh"
		rc=$?
		if [ $rc = 0 ]; then
			ssh "${SSHO[@]}" "$H" "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
		else
			say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
		fi
		exit $rc
	fi
	command -v orb >/dev/null 2>&1 || skip "no orb"
	VM=${STAGE4_VM:-}
	[ -n "$VM" ] || skip "STAGE4_VM is not set (export it from experiments/local.env)"
	case $VM in nextgen-*) ;; *)
		say "FAIL: STAGE4_VM must start with nextgen-" >&2
		exit 1
		;;
	esac
	st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
	[ -n "$st" ] || skip "no machine named $VM"
	[ "$st" = running ] || skip "the machine $VM is $st; this script does not start it"
	case $(timeout 30 orb -m "$VM" uname -m) in
	aarch64 | arm64) ARCH=arm64 ;;
	x86_64 | amd64) ARCH=amd64 ;;
	*) skip "the machine $VM is neither arm64 nor amd64" ;;
	esac
	BINL=${NEXTGEN_LINUX_BIN:-}
	if [ -z "$BINL" ]; then
		BINL=$ROOT/bin/nextgen-digest-linux-$ARCH
		(cd "$ROOT" && GOOS=linux go vet ./internal/agent/... &&
			GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go vet or go build" >&2; exit 1; }
	fi
	say "running inside $VM ($ARCH)"
	# The VM manager shows the laptop's /Users at the same path inside the machine.
	timeout 1200 orb -m "$VM" -u root env DIGEST_INSIDE=1 NEXTGEN="$BINL" TMPDIR=/var/tmp bash "$ROOT/scripts/unpack-digest.sh"
	rc=$?
	[ -z "${NEXTGEN_LINUX_BIN:-}" ] && rm -f "$BINL"
	exit $rc
fi

# ---- inside the machine, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
for t in runsc skopeo umoci sha256sum python3 flock; do
	command -v $t >/dev/null 2>&1 || { say "FAIL: needs $t" >&2; exit 1; }
done
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/digest.XXXXXX")
BIN=$NEXTGEN
CACHE=$WORK/images
NODE=node-a T=digest
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens HOLD=$WORK/hold
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 NPASS=0 NSKIP=0 SKIPPED=""
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
need() { case $OUT in *"$1"*) ;; *) fail "${2:-output} lacks \"$1\": $OUT" ;; esac; }
vf() { nx 0 view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
waitv() { # waitv SECS NAME FIELD WANT
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && { nx any view workload "$2" --tenant $T; fail "$2: $3 is \"$got\" after $1 s, want \"$4\": $(say "$OUT" | tail -12)"; }
		sleep 0.5
	done
}
# put NAME IMAGE: a service as uid 1000 that prints its image's /mark, then sleeps.
put() {
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","user":"1000","lifecycle":"service","env":{},"stop_grace":"2s","command":["sh","-c","echo \\"mark $(cat /mark)\\"; exec sleep 100000"]}}]}' \
		"$1" "$2" >"$WORK/$1.json"
	nx 0 apply -f "$WORK/$1.json" --tenant $T
	need committed "apply $1"
}
del() {
	printf '{"changes":[{"op":"delete","kind":"workload","name":"%s"}]}' "$1" >"$WORK/del-$1.json"
	nx 0 apply -f "$WORK/del-$1.json" --tenant $T
	need committed "delete $1"
}
ltag() { printf %s "$1" | sha256sum | cut -c1-32; }
blob() { printf '%s/blobs/sha256/%s' "$1" "${2#sha256:}"; }
hsum() { printf 'sha256:%s' "$(sha256sum <"$1" | cut -c1-64)"; }
# ldigest LAYOUT NAME: the manifest digest the OCI layout holds under NAME.
ldigest() {
	python3 -I -c 'import json, sys
for m in json.load(open(sys.argv[1]))["manifests"]:
    if m.get("annotations", {}).get("org.opencontainers.image.ref.name") == sys.argv[2]:
        print(m["digest"]); break' "$1/index.json" "$2"
}
# mf LAYOUT DIGEST FIELD: the manifest's config digest (config), its last layer's digest
# (last), or its layers' media types, one a line (types).
mf() {
	python3 -I -c 'import json, sys
m = json.load(open(sys.argv[1]))
f = sys.argv[2]
if f == "config": print(m["config"]["digest"])
elif f == "last": print(m["layers"][-1]["digest"])
else: print("\n".join(l["mediaType"] for l in m["layers"]))' "$(blob "$1" "$2")" "$3"
}
# name_as NAME DIGEST: the cache's name NAME now holds manifest DIGEST, under the cache's lock.
name_as() {
	flock "$CACHE/.lock" python3 -I -c 'import json, os, sys
lay, name, d = sys.argv[1:]
b = os.path.join(lay, "blobs", "sha256", d.split(":")[1])
mt = json.load(open(b)).get("mediaType", "application/vnd.oci.image.manifest.v1+json")
p = os.path.join(lay, "index.json")
idx = json.load(open(p))
idx["manifests"] = [m for m in idx["manifests"] if m.get("annotations", {}).get("org.opencontainers.image.ref.name") != name]
idx["manifests"].append({"mediaType": mt, "digest": d, "size": os.path.getsize(b), "annotations": {"org.opencontainers.image.ref.name": name}})
with open(p + ".tmp", "w") as f: json.dump(idx, f)
os.replace(p + ".tmp", p)' "$CACHE" "$1" "$2" || fail "name_as $1 $2"
}
# flip FILE WHAT: change one byte of FILE in place, its size kept: "gzip-mtime" a byte of a
# gzip header's MTIME, "middle" the byte in its middle, "config-digit" the first digit of a
# config's "created".
flip() {
	flock "$CACHE/.lock" python3 -I -c 'import sys
p, what = sys.argv[1:]
b = bytearray(open(p, "rb").read())
if what == "gzip-mtime": i = 4; b[i] ^= 1
elif what == "middle": i = len(b) // 2; b[i] ^= 0x10
else:
    i = b.index(b"created")
    while not chr(b[i]).isdigit(): i += 1
    b[i] = ord(str((int(chr(b[i])) + 1) % 10))
open(p, "wb").write(b)' "$1" "$2" || fail "flip $1 $2"
}
# nothing_runs WHY: no supervisor, no sandbox and no instance namespace on the node.
nothing_runs() {
	local s r n
	s=$(pgrep -fc 'nextgen supervise ')
	r=$(runsc --root /run/nextgen/runsc list 2>/dev/null | awk 'NR > 1' | wc -l | tr -d ' ')
	n=$(ip netns list 2>/dev/null | grep -c '^ng-')
	[ "$s" = 0 ] && [ "$r" = 0 ] && [ "$n" = 0 ] || fail "$1: $s supervisors, $r sandboxes, $n instance namespaces on the node, want none: $(runsc --root /run/nextgen/runsc list 2>&1 | tail -3)"
}
# refused NAME WORDS...: R0109 with each of WORDS in the view, not ready, its output never
# printed a mark, and nothing running, watched for 3 s across the agent's restarts.
refused() {
	local n=$1 w i end=$((SECONDS + 90))
	shift
	until [ "$(vf "$n" diagnosis.code)" = R0109 ]; do
		if [ "$(vf "$n" ready)" = ready ]; then
			nx any logs workload "$n" --tenant $T
			fail "$n runs, where it should be refused: it reports image digest $(vf "$n" image_digest), and its output is: $(say "$OUT" | head -2 | tr '\n' ' ')"
		fi
		[ "$SECONDS" -ge "$end" ] && { nx any view workload "$n" --tenant $T; fail "$n: no R0109 after 90 s: $(say "$OUT" | tail -12)"; }
		sleep 0.5
	done
	nx 0 view workload "$n" --tenant $T
	local view=$OUT
	for w in "the sandbox did not start" "nothing was unpacked" "$@"; do
		need "$w" "the view of $n"
	done
	case $view in *"mark "[A-Z]*) fail "$n's output says its process ran: $view" ;; esac
	[ "$(vf "$n" ready)" != ready ] || fail "$n is ready"
	for i in 1 2 3 4 5 6; do
		nothing_runs "$n"
		sleep 0.5
	done
	say "$view" | grep -E 'R0109|node said' | head -2 | cut -c1-400 | sed 's/^/  /'
}
# gone: wait up to 30 s until nothing runs (after a delete).
gone() {
	local end=$((SECONDS + 30))
	until [ "$(pgrep -fc 'nextgen supervise ')" = 0 ] && [ "$(ip netns list 2>/dev/null | grep -c '^ng-')" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the deleted workloads still run after 30 s"
		sleep 0.5
	done
}
# runs NAME MARK DIGEST: NAME is ready, prints mark MARK, and reports image digest DIGEST.
runs() {
	waitv 120 "$1" ready ready
	nx 0 logs workload "$1" --tenant $T
	need "mark $2" "logs workload $1"
	[ "$(vf "$1" image_digest)" = "$3" ] || fail "$1 reports image digest $(vf "$1" image_digest), not $3"
}
# make_images: busybox 1.37, then one image for each mark, each busybox with a layer that
# writes /mark; DIG_<mark> is its digest, and the cache holds it under the name the agent
# looks up for $REPO@DIGEST. Z and Y are then given zstd layers.
make_images() {
	local t m l d
	t=$(ltag "$BUSYBOX")
	mkdir -p "$CACHE"
	if grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$SHARED_CACHE/index.json" 2>/dev/null &&
		skopeo copy "oci:$SHARED_CACHE:$t" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
		say "image $BUSYBOX copied from the machine's shared cache into the run's cache"
	elif skopeo copy "docker://$BUSYBOX" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
		say "image $BUSYBOX pulled from Docker Hub into the run's cache"
	else
		m=mirror.gcr.io/library/${BUSYBOX#docker.io/library/}
		skopeo copy "docker://$m" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "copying $m: $(tail -2 "$WORK/pull.out")"
		say "image $BUSYBOX taken from $m into the run's cache, under Docker Hub's name"
	fi
	umoci unpack --image "$CACHE:$t" "$WORK/bundle" >"$WORK/umoci.out" 2>&1 || fail "umoci unpack busybox: $(tail -2 "$WORK/umoci.out")"
	for m in A B C D Y Z; do
		echo "$m" >"$WORK/bundle/rootfs/mark"
		umoci repack --image "$CACHE:mark-$m" "$WORK/bundle" >"$WORK/umoci.out" 2>&1 || fail "umoci repack mark $m: $(tail -2 "$WORK/umoci.out")"
	done
	rm -rf "$WORK/bundle"
	for m in Y Z; do
		skopeo copy --dest-compress-format zstd "oci:$CACHE:mark-$m" "oci:$WORK/zstd-$m:z" >"$WORK/skopeo.out" 2>&1 || fail "skopeo zstd mark $m: $(tail -2 "$WORK/skopeo.out")"
		# Copied into the cache by hand, blob by blob: a skopeo copy into it may reuse the
		# gzip blobs already there.
		for b in "$WORK/zstd-$m"/blobs/sha256/*; do [ -e "$CACHE/blobs/sha256/${b##*/}" ] || cp "$b" "$CACHE/blobs/sha256/"; done
		d=$(ldigest "$WORK/zstd-$m" z)
		name_as "zstd-$m" "$d"
		[ "$(mf "$CACHE" "$d" types | grep -c zstd)" -ge 1 ] || fail "the zstd image for mark $m has no zstd layer: $(mf "$CACHE" "$d" types | tr '\n' ' ')"
		rm -rf "$WORK/zstd-$m"
	done
	for m in A B C D; do
		d=$(ldigest "$CACHE" "mark-$m")
		eval "DIG_$m=$d"
		name_as "$(ltag "$REPO@$d")" "$d"
	done
	for m in Y Z; do
		d=$(ldigest "$CACHE" "zstd-$m")
		eval "DIG_$m=$d"
		name_as "$(ltag "$REPO@$d")" "$d"
	done
	for m in A B C D Y Z; do
		eval "d=\$DIG_$m"
		l=$(mf "$CACHE" "$d" types | sed 's/application\/vnd.oci.image.layer.v1.//' | tr '\n' ' ')
		say "image $REPO@$d: mark $m, layers $l"
	done
}

say "running on $(uname -s) $(uname -m); $(skopeo --version); $(umoci --version); $(runsc --version 2>/dev/null | head -1)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"

step setup
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
make_images
"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 120s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
URL="https://$(cat "$D/nextgen.tls-addr")"
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
# The registry, unreachable while $DOWN exists (U.b): the agent finds this skopeo first on its
# PATH, and it sends the real one through a proxy that nothing serves.
DOWN=$WORK/registry-down
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nif [ -e %s ]; then unset NO_PROXY no_proxy; export HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 http_proxy=http://127.0.0.1:9; fi\nexec %s "$@"\n' "$DOWN" "$(command -v skopeo)" >"$WORK/bin/skopeo"
chmod 755 "$WORK/bin/skopeo"
PATH="$WORK/bin:$PATH" NEXTGEN_TOKEN="$TOKEN_node" NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_HOLD_UNPACK=$HOLD "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" >>"$A.out" 2>&1 &
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/unpack-digest.sh"}}]}' $T >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
NAME_A=$(ltag "$REPO@$DIG_A")

step "DG.1 The name pointed at image B between the pull of A and its unpack"
printf '%s\n' "$REPO@$DIG_A" >"$HOLD"
put a1 "$REPO@$DIG_A"
end=$((SECONDS + 90))
until [ -s "$HOLD.pulled" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the agent never reached the hold after the pull: $(tail -3 "$A/log")"
	sleep 0.2
done
[ "$(cat "$HOLD.pulled")" = "$DIG_A" ] || fail "the pull returned $(cat "$HOLD.pulled"), not $DIG_A"
say "  the pull returned $DIG_A; the start is held before its unpack"
name_as "$NAME_A" "$DIG_B"
say "  the cache's name for $REPO@${DIG_A:0:19}… now holds $DIG_B"
rm -f "$HOLD"
refused a1 "$DIG_A" "$DIG_B"
grep -q "^failed .*the cache changed between the pull and the unpack" "$A/log" || fail "the agent's log has no failed line for the unpack: $(grep '^failed' "$A/log" | tail -2)"
L=$(grep '^failed .*the cache changed between the pull and the unpack' "$A/log" | head -1)
case $L in *"$DIG_A"*"$DIG_B"* | *"$DIG_B"*"$DIG_A"*) ;; *) fail "the agent's failed line does not name both digests: $L" ;; esac
say "  the agent's log: $(say "$L" | cut -c1-330)"
del a1
gone
name_as "$NAME_A" "$DIG_A"
say "PASS DG.1 the name pointed at B between the pull of A and its unpack: refused (R0109), both digests named; nothing ran"
NPASS=$((NPASS + 1))

step "DG.2 The name pointed at image B before a start, so the pull is skipped"
name_as "$NAME_A" "$DIG_B"
put a2 "$REPO@$DIG_A"
refused a2 "holds manifest $DIG_B under $REPO@$DIG_A, not the declared $DIG_A"
del a2
gone
name_as "$NAME_A" "$DIG_A"
say "PASS DG.2 the name pointed at B before a start, the pull skipped: refused (R0109), both digests named; nothing ran"
NPASS=$((NPASS + 1))

step "DG.3 Two workloads name the repository with digests A and B, at once"
put ba "$REPO@$DIG_A"
put bb "$REPO@$DIG_B"
runs ba A "$DIG_A"
runs bb B "$DIG_B"
r=$(runsc --root /run/nextgen/runsc list 2>/dev/null | awk 'NR > 1' | wc -l | tr -d ' ')
[ "$r" = 2 ] || fail "$r sandboxes run, want 2"
[ "$(vf ba ready)" = ready ] || fail "ba is no longer ready while bb runs"
say "  ba prints mark A and reports $DIG_A; bb prints mark B and reports $DIG_B; $r sandboxes"
del ba
del bb
gone
say "PASS DG.3 two workloads naming $REPO with two digests each run their own image, at once"
NPASS=$((NPASS + 1))

step "DG.4 A layer and a config changed in the cache by one byte"
LC=$(mf "$CACHE" "$DIG_C" last)
flip "$(blob "$CACHE" "$LC")" gzip-mtime
gzip -t <"$(blob "$CACHE" "$LC")" || fail "the flipped layer is no longer a gzip"
HC=$(hsum "$(blob "$CACHE" "$LC")")
say "  image C's layer $LC now hashes to $HC, and is still a gzip of the same files"
put c "$REPO@$DIG_C"
refused c "blob $LC, its layer 2 of manifest $DIG_C, hashes to $HC"
CD=$(mf "$CACHE" "$DIG_D" config)
flip "$(blob "$CACHE" "$CD")" config-digit
HD=$(hsum "$(blob "$CACHE" "$CD")")
say "  image D's config $CD now hashes to $HD"
put d "$REPO@$DIG_D"
refused d "blob $CD, its config of manifest $DIG_D, hashes to $HD"
del c
del d
gone
say "PASS DG.4 a layer and a config changed by one byte, sizes kept: each refused (R0109), both digests named; nothing ran"
NPASS=$((NPASS + 1))

step "DG.5 The zstd path"
put z "$REPO@$DIG_Z"
put y "$REPO@$DIG_Y"
runs z Z "$DIG_Z"
runs y Y "$DIG_Y"
GZ=$CACHE/gzip/${DIG_Z#sha256:} GY=$CACHE/gzip/${DIG_Y#sha256:}
[ -f "$GZ/index.json" ] && [ -f "$GY/index.json" ] || fail "no gzip copy for each zstd image: $(ls "$CACHE/gzip" | tr '\n' ' ')"
[ "$(mf "$GZ" "$(ldigest "$GZ" gzip)" config)" = "$(mf "$CACHE" "$DIG_Z" config)" ] || fail "z's gzip copy has another config"
[ ! -e "$CACHE/unpack" ] || fail "the layout made for an unpack is left: $(ls "$CACHE/unpack")"
say "  z and y run from their gzip copies, each with its own image's config; nothing left under unpack/"
del z
del y
gone
rm -rf "$GZ"
cp -a "$GY" "$GZ"
say "  z's gzip copy replaced by y's"
put z2 "$REPO@$DIG_Z"
runs z2 Z "$DIG_Z"
[ "$(mf "$GZ" "$(ldigest "$GZ" gzip)" config)" = "$(mf "$CACHE" "$DIG_Z" config)" ] || fail "z's copy was not made again: its config is $(mf "$GZ" "$(ldigest "$GZ" gzip)" config)"
say "  z2 prints mark Z: the swapped copy was not used, and z's copy was made again with z's config"
del z2
gone
LZ=$(mf "$CACHE" "$DIG_Z" last)
flip "$(blob "$CACHE" "$LZ")" middle
HZ=$(hsum "$(blob "$CACHE" "$LZ")")
put z3 "$REPO@$DIG_Z"
refused z3 "blob $LZ, its layer 2 of manifest $DIG_Z, hashes to $HZ"
del z3
gone
say "PASS DG.5 zstd images run from their gzip copies; a swapped copy is not used; a zstd layer changed in the cache is refused (R0109) though its copy is whole"
NPASS=$((NPASS + 1))

step "DG.6 busybox 1.37 named by its index's digest"
IREF=docker.io/library/busybox@$BUSYBOX_INDEX
put i "$IREF"
end=$((SECONDS + 120))
while :; do
	[ "$(vf i ready)" = ready ] && break
	if [ "$(vf i diagnosis.code)" = R0101 ]; then
		nx any view workload i --tenant $T
		case $OUT in
		*toomanyrequests* | *"rate limit"* | *"no such host"* | *"i/o timeout"*)
			say "SKIP DG.6 the registry refused the pull: $(say "$OUT" | grep 'node said' | cut -c1-200)"
			NSKIP=1
			break
			;;
		esac
		fail "i: R0101: $OUT"
	fi
	[ "$SECONDS" -ge "$end" ] && { nx any view workload i --tenant $T; fail "i is not ready after 120 s: $(say "$OUT" | tail -8)"; }
	sleep 0.5
done
if [ "$NSKIP" = 0 ]; then
	IM=$(vf i image_digest)
	[ "$(ldigest "$CACHE" "$(ltag "$IREF")")" = "$IM" ] || fail "the cache's name for $IREF does not hold $IM"
	[ -f "$(blob "$CACHE" "$BUSYBOX_INDEX")" ] || fail "the index was not kept in the cache"
	python3 -I -c 'import json, sys
idx = json.load(open(sys.argv[1]))
arch = {"x86_64": "amd64", "aarch64": "arm64"}[sys.argv[3]]
assert any(m["digest"] == sys.argv[2] and m["platform"]["architecture"] == arch for m in idx["manifests"])' "$(blob "$CACHE" "$BUSYBOX_INDEX")" "$IM" "$(uname -m)" || fail "the index does not list $IM for this machine"
	del i
	gone
	put i2 "$IREF"
	waitv 60 i2 ready ready
	[ "$(vf i2 image_digest)" = "$IM" ] || fail "i2 reports $(vf i2 image_digest), not $IM"
	del i2
	gone
	say "PASS DG.6 busybox named by its index's digest runs $IM, the manifest the index lists for $(uname -m), and again with the pull skipped"
	NPASS=$((NPASS + 1))
fi

IB=$(blob "$CACHE" "$BUSYBOX_INDEX")
# older: the cache as a release 8 agent left it for $IREF: busybox's manifest $IM under the
# reference's name, and no index.
older() {
	flock "$CACHE/.lock" rm -f "$IB"
	[ ! -e "$IB" ] && [ "$(ldigest "$CACHE" "$(ltag "$IREF")")" = "$IM" ] || fail "the cache is not as an older agent left it"
}
step "U.a A cache an older agent filled: a manifest under an index's digest, and no index"
if [ "$NSKIP" = 1 ]; then
	say "SKIP U.a the registry refused DG.6's pull"
	SKIPPED="$SKIPPED, U.a"
else
	older
	say "  the cache holds $IM under $IREF and no index $BUSYBOX_INDEX, as a release 8 agent left it"
	n0=$(grep -c 'pulled it again' "$A.out")
	put ua "$IREF"
	waitv 120 ua ready ready
	[ "$(vf ua image_digest)" = "$IM" ] || fail "ua reports $(vf ua image_digest), not $IM"
	[ -f "$IB" ] || fail "ua runs, and the index was not kept in the cache"
	[ "$(grep -c 'pulled it again' "$A.out")" = $((n0 + 1)) ] || fail "the agent's output has $(($(grep -c 'pulled it again' "$A.out") - n0)) new lines saying it pulled again, want 1: $(tail -3 "$A.out")"
	L=$(grep 'pulled it again' "$A.out" | tail -1)
	for w in "$IREF" "$IM" "could not vouch" "the registry served index $BUSYBOX_INDEX"; do
		case $L in *"$w"*) ;; *) fail "the agent's line lacks \"$w\": $L" ;; esac
	done
	say "  the agent: $(say "$L" | cut -c1-400)"
	del ua
	gone
	say "PASS U.a a cache holding busybox's manifest under its index's digest and no index: one more pull, the agent says why, the instance runs $IM, and the cache now holds the index"
	NPASS=$((NPASS + 1))
fi

step "U.b The same with the registry unreachable"
if [ "$NSKIP" = 1 ]; then
	say "SKIP U.b the registry refused DG.6's pull"
	SKIPPED="$SKIPPED, U.b"
else
	older
	: >"$DOWN"
	put ub "$IREF"
	waitv 120 ub diagnosis.code R0101
	nx 0 view workload ub --tenant $T
	for w in "$IM" "$BUSYBOX_INDEX" "so the cache cannot vouch for it" "the pull failed" "proxyconnect"; do
		need "$w" "the view of ub"
	done
	say "$OUT" | grep -E 'R0101|node said' | head -2 | cut -c1-500 | sed 's/^/  /'
	[ "$(vf ub ready)" != ready ] || fail "ub is ready with the registry unreachable"
	nothing_runs ub
	[ ! -e "$IB" ] && [ "$(ldigest "$CACHE" "$(ltag "$IREF")")" = "$IM" ] || fail "the failed pull changed the cache"
	say "  the start failed, saying both; the cache is as it was"
	rm -f "$DOWN"
	waitv 180 ub ready ready
	[ "$(vf ub image_digest)" = "$IM" ] || fail "ub reports $(vf ub image_digest), not $IM"
	[ -f "$IB" ] || fail "ub runs, and the index was not kept in the cache"
	say "  with the registry back the next start ran $IM, and the cache holds the index"
	del ub
	gone
	say "PASS U.b the same with the registry unreachable: the start fails saying the cache cannot vouch and the pull failed, the cache is left as it was, and with the registry back the next start succeeds"
	NPASS=$((NPASS + 1))
fi

step "U.c An index in the cache that does not list the manifest under its name"
# An index of image B for this machine, kept in the cache; the cache's name for REPO@INDEX holds A.
python3 -I -c 'import json, sys
arch = {"x86_64": "amd64", "aarch64": "arm64"}[sys.argv[2]]
json.dump({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [{"mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": sys.argv[1], "size": 1, "platform": {"os": "linux", "architecture": arch}}]}, open(sys.argv[3], "w"))' "$DIG_B" "$(uname -m)" "$WORK/index-b.json" || fail "writing the index"
DIG_I=$(hsum "$WORK/index-b.json")
flock "$CACHE/.lock" cp "$WORK/index-b.json" "$(blob "$CACHE" "$DIG_I")"
NAME_I=$(ltag "$REPO@$DIG_I")
name_as "$NAME_I" "$DIG_A"
say "  index $DIG_I lists $DIG_B; the cache's name for $REPO@${DIG_I:0:19}… holds $DIG_A"
put uc "$REPO@$DIG_I"
refused uc "the index $DIG_I does not list $DIG_A"
[ "$(ldigest "$CACHE" "$NAME_I")" = "$DIG_A" ] && [ -f "$(blob "$CACHE" "$DIG_I")" ] || fail "the refusal changed the cache"
del uc
gone
say "PASS U.c an index in the cache that does not list the manifest under its name is still refused (R0109), and nothing is unpacked"
NPASS=$((NPASS + 1))

STEP=end
PASSED=1
say ""
say "unpack-digest.sh: $NPASS of 9 passed$([ "$NSKIP" = 1 ] && printf ', DG.6 skipped')$SKIPPED"
