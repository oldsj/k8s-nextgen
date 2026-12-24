#!/usr/bin/env bash
# Makes the bundle: the one file that a cluster is installed from, for the processor of this machine,
# amd64 or arm64. Unpacked it is a folder `nextgen/` with our programs, stripped, the adopted ones at
# their pins, the units, the two pages with their examples, and SHA256SUMS over all of it. `nextgen`
# holds the programs and the units against that before it changes anything. The same files give the
# same bundle, byte for byte.
#
# Usage: bundle/build.sh PROGRAMS OUT
#
#   PROGRAMS   a folder that holds ngd, ng-agent, ng-fetch, ng-edge and nextgen, and ng-super linked
#              statically against musl, all release builds; and mkfs.erofs, as mkfs-erofs.sh makes it
#   OUT        the file to write, nextgen-ARCH.tar.gz
#   GVISOR     gvisor.tar.bz2 of the release below; it is fetched where this names none
set -euo pipefail

# The pins, which PLAN.md section 4 names.
RELEASE=20261222.0
case $(uname -m) in
	aarch64) SHA512=f37977f9b9dc5854832312ecc3dfdf5ae02a9cbadb229dfc01e748ae33757360e75f82d89772fd344ab1f7a663ccba773bd11eb0f10c389ede44f3a50b2dbc17 ;;
	x86_64) SHA512=31e62ce6ba3725149fc4f9012794d5922fde798af6961ef17f39021f71fcf18e5db670dc0963fd79d816c88cb4efd883e3e8c329399363eb27f4bc25f8a8930c ;;
	*) echo "build.sh: no bundle is made for $(uname -m)" >&2; exit 1 ;;
esac

[ "$#" -eq 2 ] || { echo "usage: build.sh PROGRAMS OUT" >&2; exit 2; }
PROGRAMS=$(realpath -- "$1") OUT=$(realpath -- "$2") HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
mkdir nextgen

for program in ngd ng-agent ng-super ng-fetch ng-edge nextgen; do
	strip -o "nextgen/$program" "$PROGRAMS/$program"
done
if readelf -l nextgen/ng-super | grep -q INTERP; then
	echo "build.sh: ng-super is not static, and each instance would hold a C library" >&2
	exit 1
fi
cp "$PROGRAMS/mkfs.erofs" nextgen/

if [ -z "${GVISOR:-}" ]; then
	GVISOR=$WORK/gvisor.tar.bz2
	curl -sSfL --proto '=https' --max-time 600 -o "$GVISOR" "https://storage.googleapis.com/gvisor/releases/release/$RELEASE/$(uname -m)/gvisor.tar.bz2"
fi
echo "$SHA512  $GVISOR" | sha512sum -c --quiet
tar -xjf "$GVISOR" -C nextgen --no-same-owner runsc gvisor-bin/gvisor_sentry gvisor-bin/gvisor-sentry-prewarmer gvisor-bin/gvisor-proc-umounter

cp "$HERE"/*.service nextgen/
chmod 644 nextgen/*.service
chmod 755 nextgen/gvisor-bin $(find nextgen -type f ! -name '*.service')
# What a person reads: the pages, and the examples that they apply.
mkdir nextgen/docs
cp "$HERE"/../../docs/{getting-started,an-application}.md nextgen/docs/
cp -r "$HERE/examples" nextgen/
chmod -R u=rwX,go=rX nextgen/docs nextgen/examples
(cd nextgen && find . -type f -printf '%P\n' | LC_ALL=C sort | xargs sha256sum) >SHA256SUMS
mv SHA256SUMS nextgen/

tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - nextgen | gzip -n >"$OUT"
echo "$(basename "$OUT"): $(($(stat -c %s "$OUT") >> 20)) MiB, $(($(du -sb nextgen | cut -f1) >> 20)) MiB unpacked, sha256 $(sha256sum "$OUT" | cut -d' ' -f1)"
find nextgen -type f -size +100k -printf '%s %P\n' | sort -k2 | awk '{ printf "  %.1f MiB %s\n", $1 / 1048576, $2 }'
