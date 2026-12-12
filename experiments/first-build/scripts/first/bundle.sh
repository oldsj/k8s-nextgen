#!/usr/bin/env bash
# The bundle of the first fifteen minutes (plans/first-fifteen-minutes.md, slice 1 and decision 7):
# one file a person copies to a fresh machine, unpacks, and installs from with one command.
#
#   scripts/first/bundle.sh [--arch amd64|arm64] [--out DIR]
#
# It builds the Linux binary for one architecture (amd64 by default) and writes
# DIR/nextgen-<release>-linux-<arch>.tar.gz (DIR is bin/ by default, which git ignores). The last
# line it prints is the bundle's path. Unpacked, the bundle is one folder, nextgen/:
#
#   nextgen/install            the one command: sudo ./nextgen/install
#   nextgen/bin/nextgen        the binary
#   nextgen/lib/install.sh     scripts/home-trial/install.sh, as it is, with the six unit files and
#                              backup.sh beside it, where it looks for them
#   nextgen/lib/prepare.sh     the part of scripts/stage4-vm.sh that runs inside the machine, cut
#                              out of it as it is: the packages from apt, runsc at the pinned gVisor
#                              release checked against its sha512, then stage4-vm.sh's checks
#   nextgen/RELEASE            the release, the commit, the architecture and the gVisor pin
#   nextgen/SHA256SUMS         the SHA-256 of every other file, which install checks first
#
# install, as root on the machine: checks the sums; runs prepare.sh with no image list, so it
# fills no image cache (the agent pulls its own); runs install.sh install with the binary; prints
# the seconds each part took. It changes nothing in the product and adds no step of its own: the
# node's enrolment, a gateway and the first-run objects are slice 4's. Run again, it is
# install.sh's own second run (the binary and the units replaced, the store kept).
#
# runsc is not in the bundle: prepare.sh fetches it, as stage4-vm.sh does (slice 4 carries it).
# The build is -trimpath with CGO off, so the binary names no folder of the machine it was built
# on. The archive lists its files in a fixed order, owned by root, with no extended attributes
# (a macOS tar otherwise adds its provenance attribute, which GNU tar warns about at each file).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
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
commit=$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
dirty=$(git -C "$ROOT" status --porcelain -- cmd internal go.mod go.sum 2>/dev/null | head -1)
[ -z "$dirty" ] || commit="$commit+changes"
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
	nextgen-drain.service nextgen-backup.service nextgen-backup.timer; do
	[ -f "$H/$f" ] || die "missing $H/$f"
	cp "$H/$f" "$B/lib/$f"
done
chmod 755 "$B/lib/install.sh" "$B/lib/backup.sh"
chmod 644 "$B"/lib/*.service "$B"/lib/*.timer

# stage4-vm.sh's inside part, between "cat <<'IN'" and "IN", word for word.
{
	echo '#!/usr/bin/env bash'
	echo "# Cut by scripts/first/bundle.sh from scripts/stage4-vm.sh (its inside part, as it is)."
	echo '# Usage, as root: prepare.sh setup|check GVISOR_RELEASE CACHE "IMAGES"'
	sed -n "/^cat <<'IN'\$/,/^IN\$/p" "$s4" | sed '1d;$d'
} >"$B/lib/prepare.sh"
chmod 755 "$B/lib/prepare.sh"
if ! grep -q 'apt-get install' "$B/lib/prepare.sh" || ! grep -q 'sha512sum -c' "$B/lib/prepare.sh" ||
	! grep -q '^req "runsc release-' "$B/lib/prepare.sh"; then
	die "stage4-vm.sh's inside part was not found as expected"
fi

printf 'release %s\ncommit %s\narch %s\ngvisor %s\n' "$rel" "$commit" "$arch" "$gv" >"$B/RELEASE"

cat >"$B/install" <<'INSTALL'
#!/usr/bin/env bash
# install: a one-node cluster on this machine, from the unpacked bundle (the rough path of
# plans/first-fifteen-minutes.md, slice 1). Run it as root: sudo ./nextgen/install
#   1. checks the bundle's sums;
#   2. installs the packages and runsc (lib/prepare.sh, from stage4-vm.sh) and checks the machine;
#   3. installs the server, the agent and the gateway as systemd units (lib/install.sh install).
# Extra arguments go to install.sh install, such as --node NAME.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "install: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run it as root: sudo $0"
gv=$(sed -n 's/^gvisor //p' "$here/RELEASE")
now() { date +%s; }
t0=$(now)
echo "install: release $(sed -n 's/^release //p' "$here/RELEASE"), commit $(sed -n 's/^commit //p' "$here/RELEASE")"
(cd "$here" && sha256sum --quiet --strict -c SHA256SUMS) || die "the bundle's sums do not check: nothing was changed"
echo "install: the bundle's sums check"
echo "install: packages and runsc, then the machine's checks"
t1=$(now)
bash "$here/lib/prepare.sh" setup "$gv" /var/tmp/nextgen-images "" || die "the machine is missing what is named above"
t2=$(now)
echo "install: the server, the agent and the gateway"
bash "$here/lib/install.sh" install --bin "$here/bin/nextgen" "$@"
t3=$(now)
echo "install: done in $((t3 - t0)) s (packages and runsc $((t2 - t1)) s, units $((t3 - t2)) s)"
INSTALL
chmod 755 "$B/install"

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
echo "$out/$name"
