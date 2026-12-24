#!/usr/bin/env bash
# PLAN.md's slice B2 from outside: `ng-fetch` makes one EROFS file of an image, every byte checked
# against the declared digest, and hostile input ends in a Reason and touches nothing else.
#
# Usage: sudo NG_FETCH=path/to/ng-fetch scripts/node/images.sh   (no arguments)
#   MKFS_EROFS   the mkfs.erofs to use (the one in $PATH): the bundle's, from bundle/mkfs-erofs.sh.
#           An older one is refused, and a distribution's may be: Ubuntu 24.04 has 1.7.1
#   CACHE   a folder to keep the public images in between runs (about 4 GB; removed if not given)
#   PARTS   some of "hostile odd equal random lies public" (all). All but `public` need no network
#   RANDOM_IMAGES   how many random images (300)
#
# Needs mkfs.erofs, skopeo, umoci, zstd, openssl, systemd and python3. It runs as root for the loop
# mounts and the reference; `ng-fetch` runs as a user of its own that this makes and removes. The
# registry it is given is one of ours, on this machine's own address, with a certificate of ours.
#
#   1. hostile layers and documents, made here: each ends in the Reason expected;
#   2. what the format allows and few images have, and random images: equal to umoci's, entry by entry;
#   3. PLAN.md section 4, rule 10: each file's time is kept, which 2 and 7 compare; two makings of one
#      image are the same file; and an older mkfs.erofs, which does neither, is refused;
#   4. a registry that lies about each blob, and a folder changed between `pull` and `build`;
#   5. a password: where it goes, and that no answer and no log has it; redirects;
#   6. an image whose registry the root does not list: at a private address, at this machine and at no
#      address it ends in one sentence, and a listener there counts no connection; and so at a public
#      IPv6 address of the network this machine stands in;
#   7. twenty public images (images/public.txt) by tag and by digest, in gzip and zstd, equal to umoci's;
#   8. no file and no process of its user is left anywhere but in its folder.
#
# Ends IMAGES PASS or IMAGES FAIL. The breaks: `fault::compare` in ng-fetch made to agree; and
# `Reach::new` in ng-fetch made to take every registry as listed, or to keep no `homes`.
set -u
die() {
	echo "images.sh: $*" >&2
	echo "IMAGES FAIL"
	exit 1
}
[ "$#" -eq 0 ] || die "unknown argument: $1 (it takes none)"
[ "$(id -u)" -eq 0 ] || die "needs root"
[ -n "${NG_FETCH:-}" ] && [ -x "$NG_FETCH" ] || die "NG_FETCH must name the built ng-fetch"
for tool in "${MKFS_EROFS:-mkfs.erofs}" skopeo umoci zstd openssl systemd-run python3 setpriv; do
	command -v "$tool" >/dev/null || die "$tool is needed"
done
HERE=$(cd "$(dirname "$0")" && pwd)

# In /var/tmp and not in $TMPDIR: another user must reach it, and it holds gigabytes.
WORK=$(mktemp -d /var/tmp/ngimages.XXXXXX) || die "no folder to work in"
FETCH_USER="ngimg${WORK##*.}"
FETCH_USER=$(printf '%s' "$FETCH_USER" | tr '[:upper:]' '[:lower:]')
HAS_PUBLIC='' HAS_HOME=''
cleanup() {
	mountpoint -q "$WORK/mount" && umount "$WORK/mount"
	id "$FETCH_USER" >/dev/null 2>&1 && userdel "$FETCH_USER"
	[ -z "$HAS_PUBLIC" ] || ip addr del "$PUBLIC/32" dev lo
	[ -z "$HAS_HOME" ] || ip addr del "$HOME6/128" dev lo
	rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
chmod 711 "$WORK"
mkdir "$WORK/folders" "$WORK/tls" "$WORK/tools"
useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$FETCH_USER" || die "useradd"
install -m 755 "$NG_FETCH" "$WORK/ng-fetch" || die "copying ng-fetch"
install -m 755 "$(command -v "${MKFS_EROFS:-mkfs.erofs}")" "$WORK/tools/mkfs.erofs" || die "copying mkfs.erofs"
echo "      $("$WORK/tools/mkfs.erofs" -V 2>/dev/null | head -1)"
export TOOLS="$WORK/tools:/usr/sbin:/usr/bin:/sbin:/bin"

ADDRESS=$(ip -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
[ -n "$ADDRESS" ] || die "this machine has no address of its own"
# An address of the internet that nobody announces, which this machine has while this runs.
PUBLIC=11.22.33.44
ip addr add "$PUBLIC/32" dev lo || die "this machine has $PUBLIC already"
HAS_PUBLIC=yes
# One of the addresses set aside for documents, as a machine at home has a public one.
HOME6=2001:db8:77:1::1
ip addr add "$HOME6/128" dev lo nodad || die "this machine has $HOME6 already, or no IPv6"
HAS_HOME=yes
printf '127.0.0.1 localhost loop.test\n%s registry.test blobs.test stranger.test\n%s public.test\n::1 six.test\nfe80::1 link.test\n%s both.test\n%s both.test\n%s home.test\n' "$ADDRESS" "$PUBLIC" "$ADDRESS" "$PUBLIC" "$HOME6" >"$WORK/hosts"
(
	cd "$WORK/tls" &&
		openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -keyout ca.key -out ours.pem \
			-subj "/CN=images.sh" -addext basicConstraints=critical,CA:TRUE &&
		openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout key.pem -out request.pem -subj "/CN=registry.test" &&
		printf 'subjectAltName=DNS:registry.test,DNS:blobs.test,DNS:public.test,DNS:both.test,DNS:loop.test,IP:127.0.0.1\n' >names &&
		openssl x509 -req -in request.pem -CA ours.pem -CAkey ca.key -CAcreateserial -days 2 -extfile names -out cert.pem &&
		# The real registries' authorities as well, for the images that come from their own.
		cat ours.pem /etc/ssl/certs/ca-certificates.crt >ca.pem && chmod 644 ca.pem
) >"$WORK/tls/log" 2>&1 || die "making a certificate: $(tail -3 "$WORK/tls/log")"

export WORK FETCH_USER ADDRESS PUBLIC NG_FETCH="$WORK/ng-fetch" CACHE="${CACHE:-$WORK/cache}" PORT="${PORT:-25443}"
export RANDOM_IMAGES="${RANDOM_IMAGES:-300}"
if python3 -I -B "$HERE/images/images.py"; then
	echo "IMAGES PASS"
else
	echo "IMAGES FAIL"
	exit 1
fi
