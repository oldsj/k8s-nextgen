#!/usr/bin/env bash
# Export first-build at FIRSTBUILD_REV with git archive (outside the
# repository: nothing in the shared tree changes), build the store-faults
# toolkit against it for linux/amd64, plus first-build's kvmember (gate G1)
# and the store spike's syncbench (gate G3). Binaries go to bin/<rev>/.
#   FIRSTBUILD_REV=<commit> scripts/build.sh [copy]   "copy" also copies them into the pods
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/../.." && pwd)
REV=${FIRSTBUILD_REV:?set FIRSTBUILD_REV to a commit}
REV=$(git -C "$REPO" rev-parse --short "$REV")
BUILD=${SF_BUILD_DIR:-$HOME/.cache/store-faults-build}/$REV
OUT=$HERE/bin/$REV
mkdir -p "$BUILD" "$OUT"
rm -rf "$BUILD/src"
mkdir -p "$BUILD/src"
git -C "$REPO" archive "$REV" experiments/first-build experiments/store-spike/verify/syncbench | tar -x -C "$BUILD/src"
mkdir -p "$BUILD/src/experiments/store-faults"
cp -R "$HERE/go.mod" "$HERE/cmd" "$BUILD/src/experiments/store-faults/"
[ -f "$HERE/go.sum" ] && cp "$HERE/go.sum" "$BUILD/src/experiments/store-faults/"
cd "$BUILD/src/experiments/store-faults"
go mod edit -replace "github.com/oldsj/k8s-nextgen=../first-build"
export GOOS=linux GOARCH=amd64 CGO_ENABLED=0
GOFLAGS=-mod=mod nice -n 19 go build -p 2 -trimpath -o "$OUT/sf" ./cmd/sf
cp go.sum "$HERE/go.sum" 2>/dev/null || true
(cd ../first-build && nice -n 19 go build -p 2 -trimpath -o "$OUT/kvmember" ./cmd/kvmember)
cp ../first-build/scripts/stage1a.sh "$OUT/stage1a.sh"
(cd ../store-spike/verify/syncbench && nice -n 19 go build -p 2 -trimpath -o "$OUT/syncbench" .)
echo "$REV" > "$OUT/REV"
ls -la "$OUT"
if [ "${1:-}" = copy ]; then
	source "$REPO/experiments/local.env"
	for pod in sf-0 sf-1; do
		COPYFILE_DISABLE=1 tar --no-xattrs -C "$HERE/bin" -czf - "$REV" "../dist" 2>/dev/null | kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" exec -i "$pod" -- tar -xzf - -C /work/bin || true
	done
fi
