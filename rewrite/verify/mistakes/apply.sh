#!/usr/bin/env bash
# Puts the verifier's two mistakes into a scratch copy of the source: never the tree itself.
# Usage: verify/mistakes/apply.sh SCRATCH   (SCRATCH holds a copy of rewrite/, not in a git tree)
set -eu
SRC=$1
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB=$SRC/crates/ng-api/src/lib.rs
[ -f "$LIB" ] || { echo "apply.sh: $LIB not found" >&2; exit 1; }
if git -C "$SRC" rev-parse --git-dir >/dev/null 2>&1; then
	echo "apply.sh: a scratch copy, not the tree" >&2
	exit 1
fi
cp "$HERE/verify_mistakes.rs" "$SRC/crates/ng-api/src/verify_mistakes.rs"
grep -q 'mod verify_mistakes;' "$LIB" || echo 'mod verify_mistakes;' >>"$LIB"
grep -q '/v1/forged' "$LIB" || sed -i 's|        .with_state(api)|        .route("/v1/keep", get(verify_mistakes::keep)).route("/v1/kept", get(verify_mistakes::kept)).route("/v1/forged", get(verify_mistakes::forged))\n        .with_state(api)|' "$LIB"
grep -n 'verify_mistakes' "$LIB"
