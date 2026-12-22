#!/usr/bin/env bash
# Everything a change must pass before it is merged, on a Linux machine: the gate, then the
# contract cases against a fresh `ngd` in memory, on disk, and killed before every write.
#
# Usage: CARGO_TARGET_DIR=/a/folder/outside/the/tree ./check-all.sh   (no arguments)
# Needs cargo, go, python3, jq and curl. Ends CHECK PASS or CHECK FAIL.
set -uo pipefail

fail() {
    echo "check-all: $1" >&2
    echo "CHECK FAIL"
    exit 1
}

[ "$#" -eq 0 ] || fail "unknown argument: $1 (it takes none)"
[ -n "${CARGO_TARGET_DIR:-}" ] || fail "CARGO_TARGET_DIR is not set"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
BIN=$(mktemp -d) || fail "no temporary folder"
trap 'rm -rf "$BIN"' EXIT

bash "$HERE/gate.sh" || fail "the gate"
(cd "$HERE" && cargo build --locked --release -p ng-server -p ng-storebin) || fail "the release build"
(cd "$REPO/experiments/conformance" && go build -o "$BIN/conformance" .) || fail "building the case runner"
(cd "$HERE/scripts/harness" && go build -o "$BIN/harness" .) || fail "building the harness"

export RUNNER=$BIN/conformance HARNESS=$BIN/harness NGD=$CARGO_TARGET_DIR/release/ngd
export CASES=$REPO/experiments/conformance/cases
TAGS=core,history,kinds,plan,quota,requests,secrets,tenants,writers
for mode in "" --disk --kill; do
    echo "check-all: cases ${mode:---memory}"
    # shellcheck disable=SC2086 # an empty mode is no argument
    bash "$HERE/scripts/conformance.sh" $mode "$TAGS" >"$BIN/cases.out" 2>&1
    code=$?
    if [ "$code" -ne 0 ]; then
        cat "$BIN/cases.out"
        fail "the cases ${mode:---memory}"
    fi
    tail -1 "$BIN/cases.out"
done
echo "CHECK PASS"
