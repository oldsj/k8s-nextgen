#!/usr/bin/env bash
# zstd-image.sh: an image with zstd layers runs (plans/home-cluster.md, 4.2, and "Build log:
# 4.2"). umoci 0.4.7, which the agent unpacks with, reads gzip and uncompressed layers only.
# The agent pulls such an image as it is, by the digest the workload names, and unpacks it from
# a gzip copy made on the node with the same config; the node reports the digest the workload
# named. This script shows it on a real node:
#   4.2.1  an image with zstd layers, pulled by digest, runs in the Sandbox class; the node
#          reports the digest the workload named; the files the running instance reads, and
#          every regular file of its root, have the SHA-256 of the same files taken from the
#          image's own layers by other means (skopeo's dir transport, zstd and tar, with no
#          umoci and no copy).
#   4.2.2  an image with gzip layers runs as before: unpacked from its own layers, with no copy.
#   4.2.3  a zstd image whose declared digest the registry does not hold is refused (R0101) and
#          nothing runs, as before.
#
#   scripts/zstd-image.sh                                  # the image package's test; SKIP for the node
#   . ../local.env; ZSTD_SSH=$MICROVM_SSH scripts/zstd-image.sh
#
# The zstd image is ghcr.io/home-assistant/amd64-base, the linux/amd64 manifest of its index,
# pinned by digest: two layers of application/vnd.oci.image.layer.v1.tar+zstd, 20 MB. A public
# image is used, not one built in the script, so the agent's own pull from a registry is what
# is shown; the digest fixes its bytes whatever the registry later does with the tag. If the
# registry drops it, the setup fails and says so. The gzip image is busybox 1.37 from Docker
# Hub, or from mirror.gcr.io, a mirror of Docker Hub's library images, when Docker Hub refuses
# or ZSTD_IMAGE_MIRROR=1.
#
# With ZSTD_SSH naming a machine (root or passwordless sudo, Linux with runsc, skopeo, umoci,
# zstd, GNU tar and python3), the script builds the Linux binary (or takes ZSTD_LINUX_BIN), copies it and
# itself to /var/tmp/nextgen-zstd there, and runs the node steps as root with a server and an
# agent on that machine. The images go into the run's own cache under that folder; the folder
# is removed after a pass and kept after a failure. It refuses on a machine marked live
# (/etc/nextgen/live) or where a nextgen server or agent runs, and it never creates, starts or
# stops a machine.
#
# What it relies on from nextgen: `view workload NAME --field` outcome.state, instance.state,
# instance.id, instance.generation, image_digest, diagnosis.code; the agent's execution folder
# DIR/exec/ID/bundle/rootfs; runsc's root /run/nextgen/runsc.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-all}
case $MODE in all | node) ;; *)
	echo "usage: scripts/zstd-image.sh" >&2
	exit 2
	;;
esac
ZREPO=ghcr.io/home-assistant/amd64-base
ZDIGEST=sha256:3c3c566f47b7e002ca8843891c89facea423cdd08dec4b34881f89f906398d9d
ZREF=$ZREPO@$ZDIGEST
# The same digest with its last hex digit changed: no registry holds it.
case $ZDIGEST in *d) BADDIGEST=${ZDIGEST%d}e ;; *) BADDIGEST=${ZDIGEST%?}d ;; esac
GIMAGE=docker.io/library/busybox:1.37
say() { printf '%s\n' "$*"; }

if [ "$MODE" = all ]; then
	(cd "$ROOT" && nice -n 19 go test -p 2 -count=1 ./internal/agent/image/) || { say "FAIL: go test ./internal/agent/image/" >&2; exit 1; }
	say "PASS image the gzip copy is refused unless its config is the image's and every layer is gzip (go test ./internal/agent/image/)"
	if [ -z "${ZSTD_SSH:-}" ]; then
		say ""
		say "SKIP the node steps (4.2.1 to 4.2.3): ZSTD_SSH is not set"
		exit 0
	fi
	H=$ZSTD_SSH
	RD=/var/tmp/nextgen-zstd
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6"
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $(ssh $SSHO "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	*) say "FAIL: the machine does not answer ssh, or is not amd64 (the zstd image pinned here is amd64's)" >&2; exit 1 ;;
	esac
	BINL=${ZSTD_LINUX_BIN:-}
	if [ -z "$BINL" ]; then
		BINL=$ROOT/bin/nextgen-zstd-linux-$ARCH
		(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	fi
	ssh $SSHO "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chown -R \$(id -u) $RD" &&
		ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		ssh $SSHO "$H" "cat > $RD/zstd-image.sh" <"$ROOT/scripts/zstd-image.sh" || { say "FAIL: copying to the machine" >&2; exit 1; }
	[ -z "${ZSTD_LINUX_BIN:-}" ] && rm -f "$BINL"
	ssh $SSHO "$H" "$SU \$S env ZSTD_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD ZSTD_CACHE=$RD/images ZSTD_IMAGE_MIRROR=${ZSTD_IMAGE_MIRROR:-0} bash $RD/zstd-image.sh node"
	rc=$?
	if [ $rc = 0 ]; then
		ssh $SSHO "$H" "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
	else
		say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
	fi
	exit $rc
fi

# ---- node mode: on the machine, as root ----
[ "${ZSTD_INSIDE:-0}" = 1 ] || { say "FAIL: node mode runs on the machine; run scripts/zstd-image.sh with ZSTD_SSH set" >&2; exit 1; }
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
for t in runsc skopeo umoci zstd tar sha256sum python3; do
	command -v $t >/dev/null 2>&1 || { say "FAIL: needs $t" >&2; exit 1; }
done
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/zstd.XXXXXX")
BIN=$NEXTGEN
CACHE=${ZSTD_CACHE:-$WORK/images}
NODE=node-a T=zstd
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0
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
		[ "$SECONDS" -ge "$end" ] && { nx any view workload "$2" --tenant $T; fail "$2: $3 is \"$got\" after $1 s, want \"$4\": $(say "$OUT" | tail -8)"; }
		sleep 0.5
	done
}
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
# put NAME IMAGE: a service in the Sandbox class running a shell that sleeps.
put() {
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","user":"1000","isolation":"sandbox","lifecycle":"service","env":{},"stop_grace":"2s","command":["sh","-c","echo started; exec sleep 100000"]}}]}' \
		"$1" "$2" >"$WORK/$1.json"
	nx 0 apply -f "$WORK/$1.json" --tenant $T
	need committed "apply $1"
}
ltag() { printf %s "$1" | sha256sum | cut -c1-32; }
# ldigest LAYOUT NAME: the manifest digest the OCI layout holds under NAME.
ldigest() {
	python3 -I -c 'import json, sys
for m in json.load(open(sys.argv[1]))["manifests"]:
    if m.get("annotations", {}).get("org.opencontainers.image.ref.name") == sys.argv[2]:
        print(m["digest"]); break' "$1/index.json" "$2"
}
blob() { printf '%s/blobs/sha256/%s' "$1" "${2#sha256:}"; }
# layers FILE: the media type of each layer of the manifest in FILE, one a line.
layers() { tr -d ' \n' <"$1" | sed 's/"layers":\[/\n/' | tail -1 | grep -o '"mediaType":"[^"]*"' | sed 's/"mediaType":"\([^"]*\)"/\1/'; }
config() { tr -d ' \n' <"$1" | sed -n 's/.*"config":{[^}]*"digest":"\(sha256:[0-9a-f]*\)".*/\1/p'; }
seed_gzip() {
	local t m
	t=$(ltag "$GIMAGE")
	mkdir -p "$CACHE"
	if [ "${ZSTD_IMAGE_MIRROR:-0}" != 1 ]; then
		if skopeo copy "docker://$GIMAGE" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
			say "image $GIMAGE pulled from Docker Hub into the run's cache"
			return 0
		fi
		say "Docker Hub refused $GIMAGE: $(tail -1 "$WORK/pull.out" | cut -c1-160)"
	fi
	m=mirror.gcr.io/library/${GIMAGE#docker.io/library/}
	skopeo copy "docker://$m" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "copying $m: $(tail -2 "$WORK/pull.out")"
	say "image $GIMAGE taken from $m into the run's cache, under Docker Hub's name"
}

say "running on $(uname -s) $(uname -m); $(skopeo --version); $(umoci --version); $(runsc --version 2>/dev/null | head -1)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"

step setup
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
seed_gzip
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 120s >>"$D.out" 2>>"$D.err" &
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
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" >>"$A.out" 2>&1 &
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/zstd-image.sh"}}]}' $T >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root

step "4.2.1 An image with zstd layers runs, and its files have the digests of the image's own"
# The image by other means: its manifest and blobs straight from the registry with skopeo's
# dir transport, which keeps each blob as the registry served it, and its layers extracted
# with zstd and tar. No umoci, no OCI layout, no copy.
IND=$WORK/independent X=$WORK/extracted
skopeo copy -q "docker://$ZREF" "dir:$IND" >"$WORK/ind.out" 2>&1 || fail "skopeo copy docker://$ZREF dir: $(tail -2 "$WORK/ind.out")"
got="sha256:$(sha256sum <"$IND/manifest.json" | cut -c1-64)"
[ "$got" = "$ZDIGEST" ] || fail "the manifest the registry served hashes to $got, not $ZDIGEST"
NL=$(layers "$IND/manifest.json" | wc -l | tr -d ' ')
NZ=$(layers "$IND/manifest.json" | grep -c '^application/vnd.oci.image.layer.v1.tar+zstd$')
[ "$NL" -ge 1 ] && [ "$NZ" = "$NL" ] || fail "the image's layers are not all zstd: $(layers "$IND/manifest.json" | tr '\n' ' ')"
mkdir -p "$X"
for l in $(tr -d ' \n' <"$IND/manifest.json" | sed 's/"layers":\[/\n/' | tail -1 | grep -o '"digest":"sha256:[0-9a-f]*"' | sed 's/.*sha256:\([0-9a-f]*\)"/\1/'); do
	zstd -dc "$IND/$l" | tar -x --numeric-owner -C "$X" -f - || fail "extracting layer $l with zstd and tar"
done
# Whiteouts: a later layer's .wh.NAME removes NAME; .wh..wh..opq empties its directory. This
# image's layers carry none, which the script checks, so the extraction is the image's root.
WH=$(find "$X" -name '.wh.*' | head -3)
[ -z "$WH" ] || fail "the image's layers carry whiteouts ($WH): this script does not apply them"
say "  the image by other means: manifest $got, $NL layers, all application/vnd.oci.image.layer.v1.tar+zstd, $(find "$X" -type f | wc -l | tr -d ' ') regular files"
put z "$ZREF"
waitv 180 z outcome.state converged
waitv 60 z ready ready
E=$(eid z)
say "  z converged and runs as $E"
# umoci itself refuses the image as it was pulled: the copy is what lets it run.
UB=$WORK/umoci-original
if umoci unpack --image "$CACHE:$(ltag "$ZREF")" "$UB" >"$WORK/umoci.out" 2>&1; then
	fail "umoci unpacked the zstd image as pulled: this umoci reads zstd, and the copy is not needed"
fi
grep -q 'blob is not correct mediatype' "$WORK/umoci.out" || fail "umoci refused the image as pulled for another reason: $(tail -1 "$WORK/umoci.out")"
rm -rf "$UB"
say "  umoci unpack of the image as pulled: $(tail -1 "$WORK/umoci.out" | sed 's/^ *//' | cut -c1-150)"
# The digest: what the node reports, and what the cache holds under the reference's name, is
# the digest the workload named. The gzip copy is under the cache's gzip folder, with the
# image's config.
DG=$(vf z image_digest)
[ "$DG" = "$ZDIGEST" ] || fail "the node reports image digest $DG, not the declared $ZDIGEST"
CD=$(ldigest "$CACHE" "$(ltag "$ZREF")")
[ "$CD" = "$ZDIGEST" ] || fail "the cache holds $CD under the reference's name, not $ZDIGEST"
G=$CACHE/gzip/${ZDIGEST#sha256:}
[ -f "$G/index.json" ] || fail "no gzip copy at $G"
GD=$(ldigest "$G" gzip)
[ "$(config "$(blob "$G" "$GD")")" = "$(config "$IND/manifest.json")" ] || fail "the gzip copy's config $(config "$(blob "$G" "$GD")") is not the image's $(config "$IND/manifest.json")"
[ "$(layers "$(blob "$G" "$GD")" | grep -c '^application/vnd.oci.image.layer.v1.tar+gzip$')" = "$NL" ] || fail "the gzip copy's layers: $(layers "$(blob "$G" "$GD")" | tr '\n' ' ')"
say "  the node reports image digest $DG, the declared one; the gzip copy is manifest $GD with the image's config $(config "$IND/manifest.json" | cut -c1-19)…"
# Files read by the running instance, through runsc exec, against the extraction: three
# named, and the two largest regular files of each layer.
FILES="/bin/busybox /etc/os-release /etc/apk/repositories"
for l in $(tr -d ' \n' <"$IND/manifest.json" | sed 's/"layers":\[/\n/' | tail -1 | grep -o '"digest":"sha256:[0-9a-f]*"' | sed 's/.*sha256:\([0-9a-f]*\)"/\1/'); do
	FILES="$FILES $(zstd -dc "$IND/$l" | tar -tv -f - | awk '$1 ~ /^-/ { print $3, $NF }' | sort -rn | head -2 | awk '{ print "/" $2 }' | sed 's#^/\./#/#' | tr '\n' ' ')"
done
n=0
for f in $FILES; do
	[ -f "$X$f" ] || fail "$f is not a regular file of the image"
	want=$(sha256sum <"$X$f" | cut -c1-64)
	have=$(runsc --root /run/nextgen/runsc exec "$E" sha256sum "$f" 2>&1 | cut -c1-64)
	[ "$have" = "$want" ] || fail "$f in the running instance: $have; in the image's own layers: $want"
	say "  $f  $want  (instance and image)"
	n=$((n + 1))
done
# Every regular file of the instance's root on the node against the extraction, but three the
# node writes there by design: /etc/hosts and /etc/resolv.conf (sandbox.PatchSpec) and runsc's
# overlay file, .gvisor.filestore.ID.
RF=$A/exec/$E/bundle/rootfs
[ -d "$RF" ] || fail "no root at $RF"
sums() { (cd "$1" && find . -type f ! -path ./etc/hosts ! -path ./etc/resolv.conf ! -name '.gvisor.filestore.*' -print0 | sort -z | xargs -0 sha256sum); }
sums "$X" >"$WORK/image.sums"
sums "$RF" >"$WORK/root.sums"
if ! cmp -s "$WORK/image.sums" "$WORK/root.sums"; then
	diff "$WORK/image.sums" "$WORK/root.sums" | head -6 >&2
	fail "the instance's root and the image's own layers differ (above: < the image, > the root)"
fi
say "  $n files read in the running instance, and all $(wc -l <"$WORK/root.sums" | tr -d ' ') other regular files of its root on the node (all but /etc/hosts, /etc/resolv.conf and runsc's overlay file, which the node writes), have the SHA-256 of the image's own"
say "PASS 4.2.1 an image with zstd layers runs, and its files have the digests of the image's own"

step "4.2.2 An image with gzip layers runs as before"
put g "$GIMAGE"
waitv 120 g outcome.state converged
waitv 60 g ready ready
GDIG=$(vf g image_digest)
[ "$GDIG" = "$(ldigest "$CACHE" "$(ltag "$GIMAGE")")" ] || fail "g reports $GDIG, not the cache's manifest for $GIMAGE"
GM=$(blob "$CACHE" "$GDIG")
[ -z "$(layers "$GM" | grep zstd)" ] || fail "the busybox image has zstd layers; the step needs one without"
COPIES=$(ls "$CACHE/gzip")
[ "$COPIES" = "${ZDIGEST#sha256:}" ] || fail "the cache's gzip folder holds $(say "$COPIES" | tr '\n' ' '), not only the zstd image's copy"
say "  g runs $GIMAGE, manifest $GDIG, layers $(layers "$GM" | sort -u | tr '\n' ' '); no copy of it in the cache"
say "PASS 4.2.2 an image with gzip layers runs as before, unpacked from its own layers with no copy"

step "4.2.3 A zstd image whose declared digest the registry does not hold"
put zbad "$ZREPO@$BADDIGEST"
waitv 180 zbad diagnosis.code R0101
st=$(vf zbad ready)
[ "$st" != ready ] || fail "zbad is ready"
[ "$(ls "$CACHE/gzip")" = "${ZDIGEST#sha256:}" ] || fail "a copy was made for zbad: $(ls "$CACHE/gzip" | tr '\n' ' ')"
nx any view workload zbad --tenant $T
say "$OUT" | grep -E 'R0101|cannot be pulled|said' | head -3 | sed 's/^/  /'
say "  zbad: ready is \"$st\"; no copy made"
say "PASS 4.2.3 a zstd image whose declared digest the registry does not hold is refused, R0101, and nothing runs"

STEP=end
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
PASSED=1
say ""
say "zstd-image.sh (node): 3 of 3 passed"
