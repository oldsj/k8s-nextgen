#!/usr/bin/env bash
# The core tests, and the golden store: `golden/store-0` is copied, brought to this release by
# `ngd` in one finalize entry, stopped clean, rebuilt from its log alone, and the two databases'
# digests compared. A release that cannot carry the store before it fails here.
#
# Usage: CARGO_TARGET_DIR=/a/folder tests/core/core.sh   (no arguments)
# Ends CORE PASS or CORE FAIL.
set -uo pipefail

fail() {
    echo "core.sh: $1" >&2
    echo "CORE FAIL"
    exit 1
}
[ "$#" -eq 0 ] || fail "unknown argument: $1 (it takes none)"
[ -n "${CARGO_TARGET_DIR:-}" ] || fail "CARGO_TARGET_DIR is not set"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
WORK=$(mktemp -d) || fail "no temporary folder"
PID=""
cleanup() {
    [ -z "$PID" ] || { kill "$PID" && wait "$PID"; } 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

# The workspace's lock file, so that every crate is the version the workspace pins. Cargo takes
# out of the copy what this package does not use, which --locked would refuse.
cp "$ROOT/Cargo.lock" "$HERE/Cargo.lock" || fail "no lock file"
(cd "$HERE" && cargo clippy --offline --all-targets -- -D warnings && cargo test --offline) || fail "the tests"

(cd "$ROOT" && cargo build --locked -p ng-server -p ng-storebin) || fail "the build of ngd and ngstore"
NGD=$CARGO_TARGET_DIR/debug/ngd STORE=$CARGO_TARGET_DIR/debug/ngstore
cp -R "$ROOT/golden/store-0" "$WORK/store" || fail "no golden store"
: >"$WORK/tokens" && chmod 600 "$WORK/tokens"
"$NGD" token add "$WORK/tokens" ann admin root never >/dev/null || fail "a token"
"$NGD" --store "$WORK/store" --listen 127.0.0.1:0 --tokens "$WORK/tokens" >"$WORK/out" 2>&1 &
PID=$!
for _ in $(seq 1 300); do
    grep -q 'ngd: listening' "$WORK/out" && break
    kill -0 "$PID" 2>/dev/null || fail "ngd refused the golden store: $(cat "$WORK/out")"
    sleep 0.1
done
grep -q 'ngd: listening' "$WORK/out" || fail "ngd did not open the golden store in 30 s: $(cat "$WORK/out")"
kill "$PID"
wait "$PID" || fail "ngd's clean stop: $(cat "$WORK/out")"
PID=""
DB=$(find "$WORK/store" -name '*.db' | head -1)
opened=$("$STORE" digest --db "$DB") || fail "the digest of the opened store"
"$STORE" rebuild --dir "$WORK/store" --out "$WORK/rebuilt.db" || fail "the rebuild from the log"
rebuilt=$("$STORE" digest --db "$WORK/rebuilt.db") || fail "the digest of the rebuilt store"
[ -n "$opened" ] && [ "$opened" = "$rebuilt" ] || fail "the store opened is $opened, and rebuilt from its log $rebuilt"
echo "core.sh: golden/store-0 opened, finalized and rebuilt: $opened"
echo "CORE PASS"
