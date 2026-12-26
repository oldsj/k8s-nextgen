#!/usr/bin/env bash
# Makes the bundle: the one file that a cluster is installed from, for the processor of this machine,
# amd64 or arm64. Unpacked it is a folder `nextgen/` with our programs, stripped, the adopted ones at
# their pins, the units, the two pages with their examples, BUNDLE, which says which one it is, and
# SHA256SUMS over all of it. `nextgen` holds the programs and the units against that before it changes
# anything. The same files give the same bundle, byte for byte.
#
# Whoever releases it signs the sums, on a machine of their own, and adds the file to the folder:
#   openssl dgst -sha384 -sign KEY -out nextgen/SHA256SUMS.sig nextgen/SHA256SUMS
# `nextgen` takes one that is not signed only where --unsigned is typed.
#
# Usage: bundle/build.sh PROGRAMS OUT
#
#   PROGRAMS   a folder that holds our six programs, as programs.sh makes them, and mkfs.erofs with
#              mkfs.erofs.txt, as mkfs-erofs.sh makes them
#   OUT        the file to write, nextgen-ARCH.tar.gz
#   GVISOR     gvisor.tar.bz2 of the release below; it is fetched where this names none
#   NUMBER     another number than the one below, for a bundle of your own: a machine is raised only to a
#              higher one than it has
set -euo pipefail

# One higher with each bundle that is released. The release, which is the cluster version, is in ng-model
# and moves only with the seed, the store's layout or the node protocol.
NUMBER=${NUMBER:-1}

# The pins, which PLAN.md section 4 names.
RELEASE=20261222.0
RESTIC=0.20.0
LICENSE=6f08a01a9fab5b24e139a09f15cc24a73087c7bc09e3bacf099fdf2d767bf897
GVISOR_LICENSE=0fbab5c58efbdf6d31e8085214f2dd821659c03d73cff3ed2b08e98826ea1cd9
case $(uname -m) in
	aarch64) ARCH=arm64 SHA256=1188daded239bccb5952a01d2ad33e77a0d3dc34f9d9fc1e7fdda618d44938ef SHA512=f37977f9b9dc5854832312ecc3dfdf5ae02a9cbadb229dfc01e748ae33757360e75f82d89772fd344ab1f7a663ccba773bd11eb0f10c389ede44f3a50b2dbc17 ;;
	x86_64) ARCH=amd64 SHA256=0ccd9fa7885074a24603b051e01bf9bd8b5e45d6a1791e9d9887e9e9372107f7 SHA512=31e62ce6ba3725149fc4f9012794d5922fde798af6961ef17f39021f71fcf18e5db670dc0963fd79d816c88cb4efd883e3e8c329399363eb27f4bc25f8a8930c ;;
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
# Whoever has the key of the tests would sign for everyone.
if grep -q nextgen-test-key nextgen/nextgen; then
	echo "build.sh: nextgen was built with the feature test-key, which no bundle is" >&2
	exit 1
fi

fetch() { curl -sSfL --proto '=https' --max-time 600 -o "$1" "$2"; }
if [ -z "${GVISOR:-}" ]; then
	GVISOR=$WORK/gvisor.tar.bz2
	fetch "$GVISOR" "https://storage.googleapis.com/gvisor/releases/release/$RELEASE/$(uname -m)/gvisor.tar.bz2"
fi
echo "$SHA512  $GVISOR" | sha512sum -c --quiet
tar -xjf "$GVISOR" -C nextgen --no-same-owner runsc gvisor-bin/gvisor_sentry gvisor-bin/gvisor-sentry-prewarmer gvisor-bin/gvisor-proc-umounter

# Neither gVisor's archive nor restic's one program comes with its license, so each is fetched beside it.
fetch gvisor-license "https://raw.githubusercontent.com/google/gvisor/release-$RELEASE/LICENSE"
fetch restic.bz2 "https://github.com/restic/restic/releases/download/v$RESTIC/restic_${RESTIC}_linux_$ARCH.bz2"
fetch LICENSE "https://raw.githubusercontent.com/restic/restic/v$RESTIC/LICENSE"
printf '%s  %s\n' "$SHA256" restic.bz2 "$LICENSE" LICENSE "$GVISOR_LICENSE" gvisor-license | sha256sum -c --quiet
bunzip2 -c restic.bz2 >nextgen/restic

cp "$HERE"/*.service nextgen/
chmod 644 nextgen/*.service
chmod 755 nextgen/gvisor-bin $(find nextgen -type f ! -name '*.service')
# What a person reads: the pages, and the examples that they apply.
mkdir nextgen/docs nextgen/licenses
cp LICENSE nextgen/licenses/restic.txt
cp gvisor-license nextgen/licenses/gvisor.txt
cp "$PROGRAMS/mkfs.erofs.txt" nextgen/licenses/erofs-utils.txt
cp "$HERE"/../../docs/{getting-started,an-application}.md nextgen/docs/
cp -r "$HERE/examples" nextgen/
chmod -R u=rwX,go=rX nextgen/docs nextgen/licenses nextgen/examples
# The runtime's name is the sum over the lines of its files in SHA256SUMS.
(cd nextgen && sha256sum gvisor-bin/gvisor-proc-umounter gvisor-bin/gvisor-sentry-prewarmer gvisor-bin/gvisor_sentry ng-super runsc) >runtime
printf '{"bundle":%d,"arch":"%s","runtime":"%s","commit":"%s",%s\n' "$NUMBER" "$ARCH" "$(sha256sum runtime | cut -d' ' -f1)" \
	"$(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo unknown)" "$(nextgen/ngd release | cut -c2-)" >nextgen/BUNDLE
chmod 644 nextgen/BUNDLE
(cd nextgen && find . -type f -printf '%P\n' | LC_ALL=C sort | xargs sha256sum) >SHA256SUMS
mv SHA256SUMS nextgen/

tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - nextgen | gzip -n >"$OUT"
echo "$(basename "$OUT"): $(($(stat -c %s "$OUT") >> 20)) MiB, $(($(du -sb nextgen | cut -f1) >> 20)) MiB unpacked, sha256 $(sha256sum "$OUT" | cut -d' ' -f1)"
find nextgen -type f -size +100k -printf '%s %P\n' | sort -k2 | awk '{ printf "  %.1f MiB %s\n", $1 / 1048576, $2 }'
