#!/usr/bin/env bash
# The compile-time demonstrations: each feature adds one mistake to the code, and the compiler
# must refuse it, except demo-escape, which must compile (it is the hole a check outside the
# compiler covers), and the Go program, which shows what Go accepts.
#
#   experiments/rust-core/demos.sh          # prints each verdict and the compiler's first error
#
# CARGO_TARGET_DIR is honoured. The last line is DEMOS OK or DEMOS WRONG.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE" || exit 1
wrong=0

expect() { # expect fail|compile package feature
	local want=$1 pkg=$2 feat=$3 out code
	out=$(cargo check -q -p "$pkg" --features "$feat" 2>&1)
	code=$?
	if [ "$want" = fail ] && [ $code -ne 0 ]; then
		echo "refused  $pkg --features $feat"
		printf '%s\n' "$out" | grep -E '^error\[' | sed 's/^/         /'
	elif [ "$want" = compile ] && [ $code -eq 0 ]; then
		echo "compiles $pkg --features $feat (as expected: the hole)"
	else
		echo "WRONG    $pkg --features $feat: wanted $want, cargo exited $code"
		wrong=1
	fi
}

expect fail rust-core demo-walker         # a new type construct: every walker named
expect fail decide demo-store-write       # a controller's function writes what it read
expect fail decide demo-store-crate       # a controller's function reaches the store
expect fail decide demo-clock             # a controller's function reads the clock
expect compile decide demo-escape         # ... after `extern crate std`: compiles
expect fail rust-core demo-forge          # a proof built from its fields outside authz
expect fail rust-core demo-forge-default  # a proof from Default
expect fail rust-core demo-forge-outlive  # a proof kept past its actor

if cargo test -q -p rust-core --test decide_has_no_deps >/dev/null 2>&1; then
	echo "passes   the check that decide links no std and has no dependencies"
else
	echo "WRONG    the check that decide links no std and has no dependencies fails"
	wrong=1
fi

echo "--- Go, the same shapes (go-forge/):"
(cd go-forge && go run .) || wrong=1
if (cd go-forge && go build -tags forge_field -o /dev/null . 2>&1); then
	echo "WRONG    go-forge built with a proof literal naming its unexported field"
	wrong=1
fi

[ $wrong -eq 0 ] && echo "DEMOS OK" || echo "DEMOS WRONG"
exit $wrong
