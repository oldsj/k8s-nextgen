#!/usr/bin/env bash
# All the checks that need no node, on a Linux machine, in three parts:
#
#   gate      gate.sh, then ADR 0018 from outside against `ngd` as it ships (scripts/tls.sh), the
#             command line against the same (scripts/cli.sh), the values of secrets
#             (scripts/secrets.sh, killed at each step of a change), what a person and another
#             tenant read of it all (scripts/views.sh), and what is ordered and recorded of backups,
#             on a fake node (scripts/backups-control.sh);
#   control   what wakes its controllers (scripts/node/control.py), what they decide and say
#             (scripts/controllers.sh). In CI once a day, and not for each change;
#   cases     the contract cases against a test build of it with the plain listener, in memory, on
#             disk, and killed before every write, beside each other; then its side of the node link
#             against nodes that lie (scripts/node/link.py).
#
# Usage: CARGO_TARGET_DIR=/a/folder/outside/the/tree ./check-all.sh [gate | control | cases]
#
# With no part it runs all three, one after another: they judge by time in places, and nobody has
# shown that they may share a machine that others use too. CI gives each a machine of its own.
# FIRST_PORT is the first of 30 loopback ports for it, of those from 27850 to 27999.
#
# Needs cargo, and for `gate` cargo-deny, go, python3, jq, curl, strace and a sudo that asks nothing,
# for `control` python3, for `cases` go and python3. It stops at the first that fails, and ends CHECK PASS, with
# the part's name if it was one part, or CHECK FAIL.
set -uo pipefail

PARTS=(gate control cases)

fail() {
    echo "check-all: $1" >&2
    echo "CHECK FAIL"
    exit 1
}

if [ "$#" -gt 0 ]; then
    [ "$#" -eq 1 ] && [[ " ${PARTS[*]} " == *" $1 "* ]] || fail "unknown argument: $* (it takes one part of: ${PARTS[*]})"
fi
[ -n "${CARGO_TARGET_DIR:-}" ] || fail "CARGO_TARGET_DIR is not set"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
RELEASE=$CARGO_TARGET_DIR/release
BIN=$(mktemp -d) || fail "no temporary folder"
modes=()
ends() {
    # Those of the three that still run, when one failed or the check was stopped.
    [ "${#modes[@]}" -eq 0 ] || kill "${modes[@]}" 2>/dev/null
    wait
    rm -rf "$BIN"
}
trap ends EXIT

build() {
    (cd "$HERE" && cargo build --locked --release "$@") || fail "cargo build --release $*"
}

# script PATH [ARGUMENT...]: runs it, and shows what it printed only if it fails.
script() {
    local path=$1 with=bash start=$SECONDS
    shift
    [[ $path != *.py ]] || with=python3
    echo "check-all: $path"
    if ! "$with" "$HERE/$path" "$@" >"$BIN/script.out" 2>&1; then
        cat "$BIN/script.out"
        fail "$path ($((SECONDS - start)) s)"
    fi
    echo "$(tail -1 "$BIN/script.out") ($((SECONDS - start)) s)"
}

# `ngd` is always built alone, so that what ships has no feature that another program asked for.
part_gate() {
    bash "$HERE/gate.sh" || fail "the gate"
    build -p ng-server
    build -p ng-crypto --example tls-client
    build -p ng-cli
    NGD=$RELEASE/ngd CLIENT=$RELEASE/examples/tls-client script scripts/tls.sh
    build -p ng-fakenode
    NGD=$RELEASE/ngd NEXTGEN=$RELEASE/nextgen FAKENODE=$RELEASE/ng-fakenode script scripts/cli.sh
    build -p ng-api --example routes
    script scripts/secrets.sh "$RELEASE"
    script scripts/views.sh "$RELEASE"
    script scripts/backups-control.sh "$RELEASE"
}

part_control() {
    build -p ng-server
    build -p ng-fakenode
    script scripts/node/control.py "$RELEASE"
    script scripts/controllers.sh "$RELEASE"
}

part_cases() {
    build -p ng-storebin
    build -p ng-server --features plain-listener
    # Moved, so that nobody takes the test build for the one that ships.
    mv "$RELEASE/ngd" "$BIN/ngd-plain" || fail "the test build of ngd"
    (cd "$REPO/experiments/conformance" && go build -o "$BIN/conformance" .) || fail "building the case runner"
    (cd "$HERE/scripts/harness" && go build -o "$BIN/harness" .) || fail "building the harness"
    export RUNNER=$BIN/conformance HARNESS=$BIN/harness NGD=$BIN/ngd-plain NGSTORE=$RELEASE/ngstore
    export CASES=$REPO/experiments/conformance/cases
    local tags=adr,core,history,kinds,plan,quota,requests,secrets,tenants,writers
    local port=${FIRST_PORT:-27900} names=(memory disk kill) i failed=()
    echo "check-all: the cases, ${names[*]}"
    for i in 0 1 2; do
        local flag=()
        [ "$i" -eq 0 ] || flag=("--${names[i]}")
        # Ten ports each. Each makes a folder of its own.
        FIRST_PORT=$((port + 10 * i)) bash "$HERE/scripts/conformance.sh" ${flag[@]+"${flag[@]}"} "$tags" >"$BIN/${names[i]}.out" 2>&1 &
        modes[i]=$!
    done
    for i in 0 1 2; do
        if wait "${modes[i]}"; then
            grep '^kill-proxy: [0-9]' "$BIN/${names[i]}.out"
            echo "${names[i]}: $(grep '^conformance.sh: store' "$BIN/${names[i]}.out" | cut -d, -f2 | cut -d' ' -f2-3): $(tail -1 "$BIN/${names[i]}.out")"
        else
            cat "$BIN/${names[i]}.out"
            failed+=("${names[i]}")
        fi
        unset "modes[i]"
    done
    [ "${#failed[@]}" -eq 0 ] || fail "the cases: ${failed[*]}"
    build -p ng-server
    build -p ng-fakenode
    script scripts/node/link.py "$RELEASE"
}

for part in "${@:-${PARTS[@]}}"; do
    started=$SECONDS
    "part_$part"
    echo "check-all: $part ok ($((SECONDS - started)) s)"
done
echo "CHECK PASS${1:+ of $1 alone}"
