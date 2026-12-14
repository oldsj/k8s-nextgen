#!/usr/bin/env bash
# image-list.sh: an image declared by the digest of a Docker manifest list runs
# (plans/home-in-shadow.d/img1.md). Most public images on Docker Hub are published as a Docker
# manifest list (application/vnd.docker.distribution.manifest.list.v2+json), not an OCI index.
# The node keeps the list, checks that it hashes to the declared digest and names the manifest
# it runs for this machine, and keeps that manifest as the registry served it, so its bytes hash
# to what the list names. On a node installed by the pages (getting-started.md, step 1):
#   1  ntfy named by its list's digest starts in the Sandbox class and answers on its port
#      (GET /v1/health says healthy).
#   2  `nextgen view workload` prints both digests: the declared list's, and the manifest the
#      list names for the node's platform, which is the image digest the node reports.
#   3  the list's digest with one hex digit changed runs nothing (no registry holds it, so the
#      pull fails); and the list the node keeps, with one hex digit of it changed in the node's
#      image cache, is refused with R0109 at the next start that skips the pull, both digests
#      named, nothing run. The kept list is put back afterwards.
#   4  busybox 1.37 named by the digest of its OCI index still starts and answers, and reports
#      the manifest its index names for the node's platform.
#
#   bash scripts/image-list.sh                                  # SKIP: IMG_SSH is not set
#   IMG_SSH=HOST [IMG_SSH_CONFIG=FILE] [IMG_BUNDLE=FILE] bash scripts/image-list.sh
#
# The images are pinned by digest: binwiederhier/ntfy v2.15.0's manifest list, and busybox
# 1.37's OCI index (the one scripts/unpack-digest.sh DG.6 runs). Both come from Docker Hub; if it
# refuses or drops either, the step fails and says so.
#
# With IMG_SSH naming a machine (amd64 or arm64, Ubuntu, passwordless sudo, made for the run), the
# script builds the bundle (scripts/first/bundle.sh, or takes IMG_BUNDLE), copies it and itself to
# /var/tmp/nextgen-img1 there, and runs the node's half as root. The first run installs by the
# pages (`sudo ./nextgen/install`). A later run on the same machine deletes this script's
# workloads, empties the node's image cache, puts the bundle's binary and agent unit in place of
# the installed ones, and restarts the server and the agent (not install's path). It refuses a
# machine marked live (/etc/nextgen/live) or an install it did not make. It leaves the install and
# its workloads on the machine: the machine was made for the run, so delete it.
#
# What it relies on from nextgen: `install`; `apply -f FILE --wait`; `view workload NAME --tenant
# root/home` and its fields address, image_digest, diagnosis.code, ready; the agent's image cache
# /var/lib/nextgen/images, an OCI layout.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
RD=/var/tmp/nextgen-img1
LIST=sha256:aa10e84da624f65be107f9317dbf6e212fa812e0ebf62e74d032d0762eccc930 # ntfy v2.15.0, a Docker manifest list
LREPO=docker.io/binwiederhier/ntfy
INDEX=sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec # busybox 1.37, an OCI index
IREPO=docker.io/library/busybox
say() { printf '%s\n' "$*"; }

# ---- the laptop's half ----
if [ "${IMG_INSIDE:-0}" != 1 ]; then
	if [ -z "${IMG_SSH:-}" ]; then
		for n in 1 2 3 4; do say "SKIP image-list $n: IMG_SSH is not set: no machine to install a node on"; done
		exit 0
	fi
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${IMG_SSH_CONFIG:-}" ] && SSHO=(-F "$IMG_SSH_CONFIG" "${SSHO[@]}")
	sn() { ssh "${SSHO[@]}" "$IMG_SSH" "$@"; }
	lfail() { say "FAIL in step \"$1\": $2" >&2; [ -n "${W:-}" ] && rm -rf "$W"; exit 1; }
	case $(sn uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) lfail setup "the machine named by IMG_SSH does not answer, or is neither amd64 nor arm64" ;;
	esac
	W=$(mktemp -d "${TMPDIR:-/tmp}/image-list.XXXXXX")
	if [ -n "${IMG_BUNDLE:-}" ]; then
		BUNDLE=$IMG_BUNDLE
		[ -f "$BUNDLE" ] || lfail setup "IMG_BUNDLE names no file"
	else
		BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --arch "$ARCH" --out "$W" 2>"$W/bundle.err" | tail -1)
		[ -f "$BUNDLE" ] || lfail setup "scripts/first/bundle.sh: $(tail -3 "$W/bundle.err")"
	fi
	sn "sudo -n mkdir -p $RD && sudo -n chown \$(id -u) $RD && rm -rf $RD/nextgen $RD/b.tar.gz" &&
		sn "cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" &&
		sn "cat >$RD/image-list.sh" <"$0" || lfail setup "copying to the machine"
	rm -rf "$W"
	say "bundle $(basename "$BUNDLE") copied to the machine named by IMG_SSH"
	sn "sudo -n env IMG_INSIDE=1 IMG_ARCH=$ARCH bash $RD/image-list.sh"
	exit $?
fi

# ---- on the node, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
cd "$RD" || exit 1
B=$RD/nextgen BIN=/usr/local/bin/nextgen CACHE=/var/lib/nextgen/images ARCH=${IMG_ARCH:-amd64}
STEP=setup NPASS=0
step() { STEP=$1; say ""; say "== $1"; }
note() { say "   $*"; }
pass() { say "PASS $*"; NPASS=$((NPASS + 1)); }
fail() { say "FAIL in step \"$STEP\": $*" >&2; exit 1; }
nx() { OUT=$("$BIN" "$@" 2>&1 </dev/null); CODE=$?; }
vf() { "$BIN" view workload "$1" --tenant root/home --field "$2" 2>/dev/null </dev/null | sed 's/^"\(.*\)"$/\1/'; }
del() {
	printf '{"changes":[{"op":"delete","kind":"workload","name":"%s"}]}' "$1" >"$RD/del-$1.json"
	"$BIN" apply -f "$RD/del-$1.json" >/dev/null 2>&1 </dev/null
}
# platform FILE: the digest the index or list in FILE names for linux on this machine.
platform() {
	python3 -I -c 'import json, sys
for m in json.load(open(sys.argv[1]))["manifests"]:
    p = m.get("platform", {})
    if p.get("os") == "linux" and p.get("architecture") == sys.argv[2]:
        print(m["digest"]); break' "$1" "$ARCH"
}
mtype() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get("mediaType", ""))' "$1"; }
hsum() { printf 'sha256:%s' "$(sha256sum <"$1" | cut -c1-64)"; }
# workload NAME IMAGE COMMAND...: a workload file of the page's form, serving on port 8080.
workload() {
	local n=$1 img=$2 c
	shift 2
	c=$(printf '"%s", ' "$@")
	printf 'export const w = workload("%s", {\n  image: "%s",\n  user: "1000",\n  command: [%s],\n  ports: [{ port: 8080 }],\n});\n' \
		"$n" "$img" "${c%, }" >"$RD/$n.ts"
}
# answers NAME PATH WORD: NAME's instance answers PATH on port 8080 with WORD in it, within 30 s.
answers() {
	local a end=$((SECONDS + 30))
	a=$(vf "$1" address)
	[ -n "$a" ] || return 1
	until ANSWER=$(curl -fsS -m 5 "http://[$a]:8080$2" 2>&1) && case $ANSWER in *"$3"*) true ;; *) false ;; esac; do
		[ $SECONDS -lt $end ] || return 1
		sleep 1
	done
}

step "setup: the install by the pages"
[ -x "$B/install" ] || fail "no unpacked bundle in $B"
if [ ! -f /etc/nextgen/agent.env ]; then
	"$B/install" >"$RD/install.out" 2>&1 || fail "install: $(tail -5 "$RD/install.out")"
	touch "$RD/installed-by-img1"
	note "$(grep -m1 '^install: done' "$RD/install.out" | cut -c1-120)"
elif [ -f "$RD/installed-by-img1" ]; then
	for w in l1 l2 l3 i1; do del $w; done
	end=$((SECONDS + 60))
	until [ "$(pgrep -fc 'nextgen supervise ')" = 0 ]; do [ $SECONDS -lt $end ] || fail "this script's workloads still run 60 s after their delete"; sleep 1; done
	systemctl stop nextgen-agent.service || fail "stopping the agent"
	find "$CACHE" -mindepth 1 -maxdepth 1 ! -name .lock -exec rm -rf {} + || fail "emptying the image cache"
	install -m 755 "$B/bin/nextgen" "$BIN.new" && mv -f "$BIN.new" "$BIN" || fail "putting the binary in place"
	install -m 644 "$B/lib/nextgen-agent.service" /etc/systemd/system/nextgen-agent.service || fail "putting the agent's unit in place"
	systemctl daemon-reload
	systemctl restart nextgen-server.service nextgen-agent.service || fail "restarting the server and the agent"
	end=$((SECONDS + 60))
	until "$BIN" status >/dev/null 2>&1; do [ $SECONDS -lt $end ] || fail "the server does not answer 60 s after its restart"; sleep 1; done
	note "this script's workloads deleted, the image cache emptied, the bundle's binary and agent unit put in place, the server and the agent restarted (not install's path)"
else
	fail "this machine holds an installation this script did not make"
fi
note "release $(sed -n 's/^release //p' "$B/RELEASE"), commit $(sed -n 's/^commit //p' "$B/RELEASE" | cut -c1-12); $(skopeo --version); $(umoci --version 2>&1 | head -1); linux/$ARCH"

step "1 ntfy named by its Docker manifest list's digest"
skopeo inspect --raw "docker://$LREPO@$LIST" >"$RD/list.json" 2>"$RD/list.err" || fail "skopeo inspect $LREPO@$LIST: $(tail -2 "$RD/list.err")"
[ "$(hsum "$RD/list.json")" = "$LIST" ] || fail "the registry served $(hsum "$RD/list.json") for $LIST"
[ "$(mtype "$RD/list.json")" = application/vnd.docker.distribution.manifest.list.v2+json ] || fail "$LIST is of media type $(mtype "$RD/list.json"), not a Docker manifest list"
P=$(platform "$RD/list.json")
[ -n "$P" ] || fail "the list names no manifest for linux/$ARCH"
note "the registry serves $LIST as a Docker manifest list; it names $P for linux/$ARCH"
workload l1 "$LREPO@$LIST" ntfy serve --listen-http :8080
nx apply -f "$RD/l1.ts" --wait
[ "$CODE" = 0 ] || fail "apply l1 exit $CODE, diagnosis $(vf l1 diagnosis.code): $(say "$OUT" | grep -m1 -E 'the node said|refused|failed' | sed 's/^ *//' | cut -c1-600)"
answers l1 /v1/health '"healthy":true' || fail "l1 does not answer /v1/health on port 8080: ${ANSWER:-no address}"
pass "image-list 1 ntfy named by its Docker manifest list's digest started in the Sandbox class and answers on port 8080: $ANSWER"

step "2 view workload prints both digests"
nx view workload l1 --tenant root/home
[ "$CODE" = 0 ] || fail "view workload l1: $OUT"
case $OUT in *"$LIST"*) ;; *) fail "view workload l1 does not print the declared $LIST: $OUT" ;; esac
case $OUT in *"$P"*) ;; *) fail "view workload l1 does not print the platform's $P: $OUT" ;; esac
[ "$(vf l1 image_digest)" = "$P" ] || fail "l1 reports image digest $(vf l1 image_digest), not $P"
note "$(say "$OUT" | grep -A1 -m1 '^  image' | sed 's/^ *//' | tr '\n' ' ' | cut -c1-200)"
pass "image-list 2 view workload prints the declared list's digest $LIST and the platform's $P, the image digest the node reports"

step "3 a digest that is not the list's"
case $LIST in *0) BAD=${LIST%0}1 ;; *) BAD=${LIST%?}0 ;; esac
workload l2 "$LREPO@$BAD" ntfy serve --listen-http :8080
nx apply -f "$RD/l2.ts" --wait
[ "$CODE" != 0 ] || fail "l2, named by $BAD, converged"
[ "$(vf l2 ready)" = ready ] && fail "l2, named by $BAD, runs"
c2=$(vf l2 diagnosis.code)
note "the declared digest with its last hex digit changed: apply exit $CODE, $c2: $(say "$OUT" | grep -m1 -o 'manifest unknown[^;]*' | cut -c1-120)"
del l2
lb=$CACHE/blobs/sha256/${LIST#sha256:}
[ -f "$lb" ] || fail "the node's image cache does not hold the list $LIST"
cp -p "$lb" "$RD/list.kept"
hx=${P#sha256:}
case $hx in *0) nh=${hx%0}1 ;; *) nh=${hx%?}0 ;; esac
sed -i "s/$hx/$nh/" "$lb"
workload l3 "$LREPO@$LIST" ntfy serve --listen-http :8080
nx apply -f "$RD/l3.ts" --wait
c3=$(vf l3 diagnosis.code) r3=$(vf l3 ready)
nx view workload l3 --tenant root/home
v3=$OUT
cp -p "$RD/list.kept" "$lb"
[ "$c3" = R0109 ] || fail "l3, with the kept list changed, has diagnosis ${c3:-none}, not R0109 (ready: $r3): $(say "$v3" | tail -8)"
[ "$r3" = ready ] && fail "l3 runs with the kept list changed"
case $v3 in *"$LIST hashes to"*) ;; *) fail "l3's refusal does not name the declared list and what it hashes to: $v3" ;; esac
del l3
[ "$c2" = R0109 ] || note "the changed digest is $c2, not R0109: the registry holds no such manifest, so the pull fails and nothing is kept; R0109 is the kept list changed in the cache"
note "the kept list with one hex digit of its amd64 entry changed: $(say "$v3" | grep -m1 -o 'the index kept as[^)]*' | cut -c1-200)"
pass "image-list 3 the list's digest with one hex digit changed runs nothing ($c2: no registry holds it); the kept list changed by one hex digit in the cache is refused with R0109, both digests named, nothing run; the list put back"

step "4 busybox named by its OCI index's digest"
skopeo inspect --raw "docker://$IREPO@$INDEX" >"$RD/index.json" 2>"$RD/index.err" || fail "skopeo inspect $IREPO@$INDEX: $(tail -2 "$RD/index.err")"
[ "$(mtype "$RD/index.json")" = application/vnd.oci.image.index.v1+json ] || fail "$INDEX is of media type $(mtype "$RD/index.json"), not an OCI index"
IP=$(platform "$RD/index.json")
workload i1 "$IREPO@$INDEX" sh -c "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"
nx apply -f "$RD/i1.ts" --wait
[ "$CODE" = 0 ] || fail "apply i1 exit $CODE, diagnosis $(vf i1 diagnosis.code): $(say "$OUT" | grep -m1 -E 'the node said|refused|failed' | sed 's/^ *//' | cut -c1-600)"
answers i1 / hello || fail "i1 does not answer on port 8080: ${ANSWER:-no address}"
[ "$(vf i1 image_digest)" = "$IP" ] || fail "i1 reports image digest $(vf i1 image_digest), not $IP, the manifest its index names for linux/$ARCH"
pass "image-list 4 busybox 1.37 named by its OCI index's digest $INDEX started and answers on port 8080; it reports $IP, the manifest the index names for linux/$ARCH"

say ""
say "image-list.sh: $NPASS of 4 passed"
