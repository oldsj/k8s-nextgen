#!/usr/bin/env bash
# The decision budget's rule, Go and Rust, on the same 5,000 inputs.
#
#   experiments/rust-core/twin/run.sh
#
# Runs the first build's own budgetEnd through a test file laid into its package with
# `go test -overlay` (the first build's files are not changed), runs the Rust port in
# decide/, and compares the two traces line for line. Last line: TWIN SAME n or TWIN DIFFER.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
RC=$(cd "$HERE/.." && pwd)
FIRST=$(cd "$RC/../first-build" && pwd)
WORK=${WORK:-$(mktemp -d "${TMPDIR:-/tmp}/twin.XXXXXX")}
mkdir -p "$WORK"

printf '{"Replace":{"%s":"%s"}}\n' "$FIRST/internal/controllers/zz_rustcore_twin_test.go" "$HERE/budget_twin_test.go" >"$WORK/overlay.json"
(cd "$FIRST" && TWIN_OUT="$WORK/go.txt" go test -overlay "$WORK/overlay.json" -run '^TestRustCoreTwin$' -count=1 ./internal/controllers >"$WORK/go-test.out" 2>&1) ||
	{ cat "$WORK/go-test.out"; echo "TWIN DIFFER: the Go side did not run"; exit 1; }
(cd "$RC" && cargo run -q -p decide --example budget_trace >"$WORK/rust.txt") || { echo "TWIN DIFFER: the Rust side did not run"; exit 1; }

if cmp -s "$WORK/go.txt" "$WORK/rust.txt"; then
	echo "$(tail -1 "$WORK/go.txt") in both; $(grep -c ' true$' "$WORK/go.txt") of 5000 steps held"
	echo "TWIN SAME $(wc -l <"$WORK/go.txt" | tr -d ' ')"
	exit 0
fi
diff "$WORK/go.txt" "$WORK/rust.txt" | head -5
echo "TWIN DIFFER (traces kept in $WORK)"
exit 1
