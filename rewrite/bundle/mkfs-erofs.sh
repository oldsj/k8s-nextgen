#!/usr/bin/env bash
# Builds the bundle's mkfs.erofs from upstream's release, for the processor of the machine it runs
# on, amd64 or arm64: one static program of about 1 MiB, without what `ng-fetch build` does not use.
# So no lz4, lzma, zstd or zlib, no threads, no FUSE, no network, no SELinux and no libuuid.
# Upstream's own deflate cannot be left out; nothing here asks for it.
#
# Usage: bundle/mkfs-erofs.sh OUT      it writes OUT.txt too, with upstream's licenses
# Needs curl, tar, gcc and make with the C library's static half (Debian's libc6-dev has it), and
# autoconf, automake, libtool and pkg-config, since the release holds no configure script.
set -euo pipefail

# The pin, which PLAN.md section 4 names. The two sources gave the same bytes.
VERSION=1.9.4
SHA256=7d135aa2550326a5acf20f53c518aea5a8900015ce50700044e40f818c31dd80
SOURCES=(
	"https://github.com/erofs/erofs-utils/archive/refs/tags/v$VERSION.tar.gz"
	"https://git.kernel.org/pub/scm/linux/kernel/git/xiang/erofs-utils.git/snapshot/erofs-utils-$VERSION.tar.gz"
)

[ "$#" -eq 1 ] || { echo "usage: mkfs-erofs.sh OUT" >&2; exit 2; }
OUT=$(realpath -- "$1")
for tool in curl tar gcc make strip readelf aclocal autoconf automake libtoolize pkg-config; do
	command -v "$tool" >/dev/null || { echo "mkfs-erofs.sh: $tool is needed" >&2; exit 1; }
done
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

for source in "${SOURCES[@]}"; do
	curl -sSfL --proto '=https' --max-time 120 -o release.tar.gz "$source" && break
done
echo "$SHA256  release.tar.gz" | sha256sum -c --quiet
mkdir release
tar -xzf release.tar.gz -C release --strip-components=1
cd release

quietly() { "$@" >>"$WORK/log" 2>&1 || { tail -30 "$WORK/log" >&2; echo "mkfs-erofs.sh: $1 failed" >&2; exit 1; }; }
quietly ./autogen.sh
# It reads what strangers made, so it is position-independent and has the compiler's checks.
quietly ./configure CC="gcc -static-pie" \
	CFLAGS="-O2 -fPIE -fstack-protector-strong -D_FORTIFY_SOURCE=3 -ffile-prefix-map=$WORK=." \
	--disable-shared --disable-dependency-tracking --disable-multithreading --disable-fuse \
	--disable-lz4 --disable-lzma --without-zlib --without-libdeflate --without-libzstd --without-qpl \
	--without-xxhash --without-libcurl --without-openssl --without-libxml2 --without-json-c \
	--without-libnl3 --without-uuid --without-selinux
quietly make -j"$(nproc)" -C lib
quietly make -C mkfs
strip mkfs/mkfs.erofs

# What was asked for is what was made.
said=$(mkfs/mkfs.erofs -V)
[ "$said" = "mkfs.erofs (erofs-utils) $VERSION"$'\n'"available compressors: deflate" ] ||
	{ echo "mkfs-erofs.sh: it answers: $said" >&2; exit 1; }
headers=$(readelf -l mkfs/mkfs.erofs)
if [[ $headers == *INTERP* ]]; then
	echo "mkfs-erofs.sh: it is not static" >&2
	exit 1
fi
install -m 755 mkfs/mkfs.erofs "$OUT"
# What build.sh puts among the licenses.
cat COPYING LICENSES/MIT LICENSES/GPL-2.0 >"$OUT.txt"
echo "mkfs.erofs $VERSION, $(uname -m), $(stat -c %s "$OUT") bytes, sha256 $(sha256sum "$OUT" | cut -d' ' -f1)"
