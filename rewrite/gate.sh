#!/usr/bin/env bash
# The gate of FOUNDATION.md, run at every hand-back on a Linux machine: prints the count of local
# allows of the wildcard lint, builds the workspace with --locked, runs Clippy with the denied
# lints, checks/deps.sh, cargo deny (deny.toml), checks/compile.sh, cargo test and
# tests/core/core.sh. Stops at the first step that fails. Ends GATE PASS or GATE FAIL. cargo-deny
# reads the advisories from the network.
#
# Usage: CARGO_TARGET_DIR=/a/folder/outside/the/tree ./gate.sh   (no arguments)
set -uo pipefail

fail() {
    echo "gate: $1" >&2
    echo "GATE FAIL"
    exit 1
}

[ "$#" -eq 0 ] || fail "unknown argument: $1 (it takes none)"
for tool in cargo timeout python3; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool not found"
done
# The version .github/workflows/rewrite.yml installs.
DENY=0.22.3
[ "$(cargo-deny --version 2>/dev/null)" = "cargo-deny $DENY" ] ||
    fail "cargo-deny $DENY not found (it answers: $(cargo-deny --version 2>&1 | head -1)). Install that release from github.com/EmbarkStudios/cargo-deny, by the checksum in .github/workflows/rewrite.yml"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[ -n "${CARGO_TARGET_DIR:-}" ] || fail "CARGO_TARGET_DIR is not set: build output goes to a folder outside the tree"
mkdir -p "$CARGO_TARGET_DIR" || fail "cannot make $CARGO_TARGET_DIR"
TARGET=$(cd "$CARGO_TARGET_DIR" && pwd)
case "$TARGET/" in
    "$ROOT"/*) fail "CARGO_TARGET_DIR is inside the tree: $TARGET" ;;
esac

cd "$ROOT" || fail "cannot enter $ROOT"

# The wildcard lint is denied for the whole workspace. A match on a foreign non-exhaustive
# enum takes a local allow with a comment saying why; the count is printed so a hand-back
# shows it, with each place after it.
allows=$(grep -rnE --include='*.rs' '(allow|expect)\([^)]*clippy::wildcard_enum_match_arm' crates || true)
if [ -n "$allows" ]; then
    echo "gate: wildcard allows: $(printf '%s\n' "$allows" | wc -l | tr -d ' ')"
    printf '%s\n' "$allows" | sed 's/^/gate:   /'
else
    echo "gate: wildcard allows: 0"
fi

# Each step has a limit, so a step that does not return ends as a failure.
step() {
    local name=$1 seconds=$2
    shift 2
    local start=$SECONDS
    echo "gate: $name"
    if timeout "$seconds" "$@"; then
        echo "gate: $name ok ($((SECONDS - start)) s)"
    else
        fail "$name failed ($((SECONDS - start)) s)"
    fi
}

step build 3600 cargo build --workspace --all-targets --locked
step clippy 3600 cargo clippy --workspace --all-targets --locked
step deps 600 bash checks/deps.sh
step deny 600 cargo deny --locked check
step compile 3600 bash checks/compile.sh
step test 3600 cargo test --workspace --locked
step core 3600 bash tests/core/core.sh

echo "GATE PASS"
