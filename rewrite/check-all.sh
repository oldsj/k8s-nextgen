#!/usr/bin/env bash
# Everything a change must pass before it is merged, on a Linux machine: the gate, then ADR 0018
# from outside against `ngd` as it ships (scripts/tls.sh), the command line against the same
# (scripts/cli.sh), its side of the node link against nodes that lie (scripts/node/link.py) and
# what wakes its controllers (scripts/node/control.py, about two minutes), what they decide and say
# (scripts/controllers.sh, over four minutes), the values of secrets (scripts/secrets.sh, killed at
# each step of a change), what a person and another tenant read of it all (scripts/views.sh, two
# minutes), then the contract cases against a test build of it with the plain listener,
# in memory, on disk, and killed before every write.
#
# Usage: CARGO_TARGET_DIR=/a/folder/outside/the/tree ./check-all.sh   (no arguments)
# Needs cargo, cargo-deny, go, python3, jq, curl, strace and a sudo that asks nothing. Ends CHECK PASS or CHECK FAIL.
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
(cd "$HERE" && cargo build --locked --release -p ng-storebin) || fail "the release build of ngstore"
# ngd twice, each built alone: what ships speaks TLS only and cannot be asked for less.
(cd "$HERE" && cargo build --locked --release -p ng-server --features plain-listener) || fail "the test build of ngd"
cp "$CARGO_TARGET_DIR/release/ngd" "$BIN/ngd-plain" || fail "the test build of ngd"
(cd "$HERE" && cargo build --locked --release -p ng-server) || fail "the release build of ngd"
(cd "$HERE" && cargo build --locked --release -p ng-crypto --example tls-client) || fail "building our client"
(cd "$HERE" && cargo build --locked --release -p ng-cli) || fail "the release build of nextgen"
(cd "$REPO/experiments/conformance" && go build -o "$BIN/conformance" .) || fail "building the case runner"
(cd "$HERE/scripts/harness" && go build -o "$BIN/harness" .) || fail "building the harness"

echo "check-all: TLS"
if ! NGD=$CARGO_TARGET_DIR/release/ngd CLIENT=$CARGO_TARGET_DIR/release/examples/tls-client \
    bash "$HERE/scripts/tls.sh" >"$BIN/tls.out" 2>&1; then
    cat "$BIN/tls.out"
    fail "scripts/tls.sh"
fi
tail -1 "$BIN/tls.out"

echo "check-all: the command line"
if ! NGD=$CARGO_TARGET_DIR/release/ngd NEXTGEN=$CARGO_TARGET_DIR/release/nextgen \
    bash "$HERE/scripts/cli.sh" >"$BIN/cli.out" 2>&1; then
    cat "$BIN/cli.out"
    fail "scripts/cli.sh"
fi
tail -1 "$BIN/cli.out"

(cd "$HERE" && cargo build --locked --release -p ng-fakenode) || fail "building the fake node"
(cd "$HERE" && cargo build --locked --release -p ng-api --example routes) || fail "building the table of routes"
for script in node/link.py node/control.py controllers.sh secrets.sh views.sh; do
    echo "check-all: scripts/$script"
    case $script in *.py) with=python3 ;; *) with=bash ;; esac
    if ! "$with" "$HERE/scripts/$script" "$CARGO_TARGET_DIR/release" >"$BIN/script.out" 2>&1; then
        cat "$BIN/script.out"
        fail "scripts/$script"
    fi
    tail -1 "$BIN/script.out"
done

export RUNNER=$BIN/conformance HARNESS=$BIN/harness NGD=$BIN/ngd-plain NGSTORE=$CARGO_TARGET_DIR/release/ngstore
export CASES=$REPO/experiments/conformance/cases
TAGS=adr,core,history,kinds,plan,quota,requests,secrets,tenants,writers
for mode in "" --disk --kill; do
    echo "check-all: cases ${mode:---memory}"
    # shellcheck disable=SC2086 # an empty mode is no argument
    bash "$HERE/scripts/conformance.sh" $mode "$TAGS" >"$BIN/cases.out" 2>&1
    code=$?
    if [ "$code" -ne 0 ]; then
        cat "$BIN/cases.out"
        fail "the cases ${mode:---memory}"
    fi
    grep '^kill-proxy: [0-9]' "$BIN/cases.out"
    tail -1 "$BIN/cases.out"
done
echo "CHECK PASS"
