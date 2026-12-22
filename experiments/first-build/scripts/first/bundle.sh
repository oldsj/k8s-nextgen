#!/usr/bin/env bash
# The bundle of the first fifteen minutes (plans/first-fifteen-minutes.md, decision 7; slices 1 and 4):
# one file a person copies to a fresh machine, unpacks, and installs from with one command.
#
#   scripts/first/bundle.sh [--arch amd64|arm64] [--out DIR]
#
# It builds the Linux binary for one architecture (amd64 by default) and writes
# DIR/nextgen-<release>-linux-<arch>.tar.gz (DIR is bin/ by default, which git ignores). The last
# line it prints is the bundle's path. Unpacked, the bundle is one folder, nextgen/:
#
#   nextgen/install            the one command: sudo ./nextgen/install (scripts/first/install;
#                              its header says what it does, and what remove and --purge do)
#   nextgen/bin/nextgen        the binary
#   nextgen/lib/install.sh     scripts/home-trial/install.sh, as it is, with the six unit files and
#                              backup.sh beside it, where it looks for them
#   nextgen/lib/first-run.json the first-run changeset, with NAME, NODE and ADDRESS for install
#                              to fill in (scripts/first/first-run.json)
#   nextgen/runsc/             runsc and its sidecars (gvisor-bin/) at the gVisor release pinned in
#                              scripts/stage4-vm.sh, from the release's gvisor.tar.bz2, checked
#                              against its sha512 here, when the bundle is made
#   nextgen/examples/tasks/    the application page's example, examples/tasks as it is: app.ts,
#                              images.json, tasks.ts and tasks-upgraded.ts
#                              (docs/an-application.md, "What you need")
#   nextgen/RELEASE            the release, the commit, the architecture and the gVisor pin
#   nextgen/SHA256SUMS         the SHA-256 of every other file, which install checks first
#
# The gVisor archive is fetched once for each release and architecture into bin/gvisor/ (git
# ignores it) and checked against its sha512 each time a bundle is made. The build is -trimpath
# with CGO off, so the binary names no folder of the machine it was built on. The archive lists
# its files in a fixed order, owned by root, with no extended attributes (a macOS tar otherwise
# adds its provenance attribute, which GNU tar warns about at each file).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
arch=amd64 out=$ROOT/bin
while [ $# -gt 0 ]; do
	case $1 in
	--arch) arch=$2; shift 2 ;;
	--out) out=$2; shift 2 ;;
	*) echo "usage: scripts/first/bundle.sh [--arch amd64|arm64] [--out DIR]" >&2; exit 1 ;;
	esac
done
case $arch in amd64 | arm64) ;; *) echo "bundle.sh: --arch is amd64 or arm64, not $arch" >&2; exit 1 ;; esac
die() { echo "bundle.sh: $*" >&2; exit 1; }

rel=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$ROOT/internal/release/release.go")
[ -n "$rel" ] || die "no release number in internal/release/release.go"
# The commit, with "+changes" when the files the binary is built from differ from it. A tree that
# no git repository tracks, such as a copy, is built as it is, and RELEASE says so.
if git -C "$ROOT" ls-files --error-unmatch internal/release/release.go >/dev/null 2>&1; then
	commit=$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
	[ -z "$(git -C "$ROOT" status --porcelain -- cmd internal go.mod go.sum)" ] || commit="$commit+changes"
else
	commit="none, built outside a git repository"
	echo "bundle.sh: no git repository tracks $ROOT: the bundle is built from its files as they are, and its RELEASE reads \"commit $commit\"" >&2
fi
s4=$ROOT/scripts/stage4-vm.sh
gv=$(sed -n 's/^GVISOR_REL=\([0-9.]*\)$/\1/p' "$s4")
[ -n "$gv" ] || die "no GVISOR_REL in scripts/stage4-vm.sh"

mkdir -p "$out"
out=$(cd "$out" && pwd)
st=$(mktemp -d "${TMPDIR:-/tmp}/nextgen-bundle.XXXXXX")
trap 'rm -rf "$st"' EXIT
B=$st/nextgen
mkdir -p "$B/bin" "$B/lib"

echo "building nextgen for linux/$arch (release $rel, commit $commit)"
(cd "$ROOT" && CGO_ENABLED=0 GOOS=linux GOARCH=$arch nice -n 19 go build -p 2 -trimpath -o "$B/bin/nextgen" ./cmd/nextgen)

H=$ROOT/scripts/home-trial
for f in install.sh backup.sh nextgen-server.service nextgen-agent.service nextgen-gateway.service \
	nextgen-drain.service nextgen-backup.service nextgen-backup.timer nextgen-backup-request.path; do
	[ -f "$H/$f" ] || die "missing $H/$f"
	cp "$H/$f" "$B/lib/$f"
done
chmod 755 "$B/lib/install.sh" "$B/lib/backup.sh"
chmod 644 "$B"/lib/*.service "$B"/lib/*.timer

for f in install first-run.json; do
	[ -f "$HERE/$f" ] || die "missing $HERE/$f"
done
cp "$HERE/install" "$B/install" && chmod 755 "$B/install"
cp "$HERE/first-run.json" "$B/lib/first-run.json" && chmod 644 "$B/lib/first-run.json"

# The application page's example (docs/an-application.md, "What you need"): its four files, which
# import only each other.
mkdir -p "$B/examples/tasks"
for f in app.ts images.json tasks.ts tasks-upgraded.ts; do
	[ -f "$ROOT/examples/tasks/$f" ] || die "missing $ROOT/examples/tasks/$f"
	cp "$ROOT/examples/tasks/$f" "$B/examples/tasks/$f" && chmod 644 "$B/examples/tasks/$f"
done

# runsc and its sidecars, from the pinned gVisor release, checked against its sha512.
case $arch in amd64) garch=x86_64 ;; arm64) garch=aarch64 ;; esac
G=$ROOT/bin/gvisor/$gv/$garch
url=https://storage.googleapis.com/gvisor/releases/release/$gv/$garch
mkdir -p "$G"
if [ ! -f "$G/gvisor.tar.bz2" ] || [ ! -f "$G/gvisor.tar.bz2.sha512" ]; then
	echo "fetching gVisor release $gv for $garch (once; kept in bin/gvisor/)"
	if ! curl -fsSL -o "$G/gvisor.tar.bz2.new" "$url/gvisor.tar.bz2" || ! curl -fsSL -o "$G/gvisor.tar.bz2.sha512" "$url/gvisor.tar.bz2.sha512"; then
		die "could not fetch $url/gvisor.tar.bz2"
	fi
	mv -f "$G/gvisor.tar.bz2.new" "$G/gvisor.tar.bz2"
fi
if command -v sha512sum >/dev/null; then sum512() { sha512sum "$@"; }; else sum512() { shasum -a 512 "$@"; }; fi
want=$(awk '{ print $1 }' "$G/gvisor.tar.bz2.sha512")
got=$(sum512 "$G/gvisor.tar.bz2" | awk '{ print $1 }')
[ -n "$want" ] && [ "$want" = "$got" ] || die "gvisor.tar.bz2 does not match its sha512: delete $G and run again"
mkdir -p "$B/runsc"
tar -xjf "$G/gvisor.tar.bz2" -C "$B/runsc" runsc gvisor-bin || die "gvisor.tar.bz2 does not hold runsc and gvisor-bin"
chmod 755 "$B/runsc/runsc"
echo "runsc and gvisor-bin from gVisor release $gv ($garch), sha512 checked"

printf 'release %s\ncommit %s\narch %s\ngvisor %s\n' "$rel" "$commit" "$arch" "$gv" >"$B/RELEASE"

(cd "$B" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | while read -r f; do
	if command -v sha256sum >/dev/null; then sha256sum "$f"; else shasum -a 256 "$f"; fi
done) >"$B/SHA256SUMS"

name=nextgen-$rel-linux-$arch.tar.gz
list=$(cd "$st" && find nextgen | LC_ALL=C sort)
if tar --version 2>/dev/null | grep -q bsdtar; then
	(cd "$st" && printf '%s\n' "$list" | COPYFILE_DISABLE=1 tar --no-mac-metadata --no-xattrs --no-acls --no-fflags --uid 0 --gid 0 --uname root --gname root -n -cf - -T -) | gzip -n -9 >"$out/$name.new"
else
	(cd "$st" && printf '%s\n' "$list" | tar --owner=0 --group=0 --numeric-owner --no-recursion -cf - -T -) | gzip -n -9 >"$out/$name.new"
fi
mv -f "$out/$name.new" "$out/$name"
size=$(wc -c <"$out/$name" | tr -d ' ')
echo "bundle: $(printf '%s\n' "$list" | grep -c .) entries, $size bytes ($((size / 1024 / 1024)) MiB); the binary $(wc -c <"$B/bin/nextgen" | tr -d ' ') bytes"
echo "bundle: it carries the application page's example as nextgen/examples/tasks: $(printf '%s\n' "$list" | sed -n 's|^nextgen/examples/tasks/||p' | tr '\n' ' ')"
echo "$out/$name"
