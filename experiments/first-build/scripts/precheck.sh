#!/usr/bin/env bash
# The check every builder and checker runs before hand-back, from its own worktree:
#
#   scripts/precheck.sh scripts/<own script>.sh [its arguments]
#
# 1. NEXTGEN must be unset: the stage scripts vet and check the import rule only when they
#    build the binary themselves.
# 2. go build ./... and go vet ./..., at nice 19 with two jobs.
# 3. The import rule, the same test scripts/stage1.sh makes.
# 4. scripts/stage1.sh with the temporary folder as it is, then once more with TMPDIR set to
#    a path that reaches a folder through a symbolic link.
# 5. The slice's own script, with its arguments.
# It stops at the first failure and prints PRECHECK PASS or PRECHECK FAIL: <which>. Each
# step's output is kept in a folder under TMPDIR, whose path it prints; a pass removes it.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
[ -d "$ROOT/cmd/nextgen" ] || ROOT=$(pwd)
[ -d "$ROOT/cmd/nextgen" ] || { echo "PRECHECK FAIL: run it from experiments/first-build"; exit 1; }
cd "$ROOT" || exit 1
[ $# -ge 1 ] || { echo "usage: scripts/precheck.sh scripts/<own script>.sh [its arguments]"; exit 1; }
[ -f "$1" ] || { echo "PRECHECK FAIL: no script $1"; exit 1; }
if [ -n "${NEXTGEN:-}" ]; then
	echo "NEXTGEN is set; unset it: the scripts vet and check the import rule only when they build"
	echo "PRECHECK FAIL: NEXTGEN is set"
	exit 1
fi
TMPROOT=${TMPDIR:-/tmp}
LOGS=$(mktemp -d "${TMPROOT%/}/precheck.XXXXXX")
echo "logs in $LOGS"

fail() {
	echo "last lines of $LOGS/$1.log:"
	tail -15 "$LOGS/$1.log" | sed 's/^/  /'
	echo "PRECHECK FAIL: $1"
	exit 1
}
run() { # run NAME COMMAND...: one step, its output in NAME.log
	local n=$1 t
	shift
	t=$(date +%s)
	"$@" >"$LOGS/$n.log" 2>&1 || { echo "$n failed after $(($(date +%s) - t)) s"; fail "$n"; }
	echo "$n passed in $(($(date +%s) - t)) s"
}

run build nice -n 19 go build -p 2 ./...
run vet nice -n 19 go vet ./...

# The import rule (plans/stage1b.md, "Package layout"): only internal/store and cmd/kvmember
# import member; only the sqlite package imports the driver.
imports() {
	local bad
	bad=$(go list -f '{{.ImportPath}} {{join .Imports " "}}' ./cmd/... ./internal/... |
		awk '{p=$1; for (i = 2; i <= NF; i++) {
			if ($i ~ /internal\/store\/member$/ && p !~ /internal\/store$/ && p !~ /internal\/store\/member$/ && p !~ /cmd\/kvmember$/) print p " imports " $i;
			if ($i == "modernc.org/sqlite" && p !~ /internal\/store\/internal\/sqlite$/) print p " imports " $i }}')
	[ -z "$bad" ] || { echo "import rule: $bad"; return 1; }
	echo "import rule holds"
}
run imports imports

run stage1 bash scripts/stage1.sh
L=$(mktemp -d "${TMPROOT%/}/precheck-link.XXXXXX")
mkdir "$L/real" && ln -s "$L/real" "$L/link"
run stage1-symlink env TMPDIR="$L/link/" bash scripts/stage1.sh
rm -rf "$L"

own=$(basename "$1" .sh)
run "$own" bash "$@"
rm -rf "$LOGS"
echo "PRECHECK PASS (logs removed)"
