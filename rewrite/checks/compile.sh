#!/usr/bin/env bash
# Runs every compile check under checks/compile/. A check is a folder holding `run.sh`, which
# shows that a mistake fails to compile with its error and that the code compiles with the
# mistake taken out; it exits 0 when both hold. Later slices add the checks. With none, this
# passes and says so.
#
# Usage: checks/compile.sh   (no arguments)
set -uo pipefail

if [ "$#" -ne 0 ]; then
    echo "compile.sh: unknown argument: $1 (it takes none)" >&2
    echo "COMPILE FAIL"
    exit 2
fi

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DIR="$ROOT/checks/compile"
STEP_SECONDS=1800

checks=()
if [ -d "$DIR" ]; then
    for run in "$DIR"/*/run.sh; do
        [ -f "$run" ] && checks+=("$run")
    done
fi

if [ "${#checks[@]}" -eq 0 ]; then
    echo "compile: no compile checks under checks/compile/"
    echo "COMPILE PASS 0"
    exit 0
fi

failed=0
for run in "${checks[@]}"; do
    name=$(basename "$(dirname "$run")")
    if timeout "$STEP_SECONDS" bash "$run"; then
        echo "compile: $name PASS"
    else
        echo "compile: $name FAIL"
        failed=$((failed + 1))
    fi
done

if [ "$failed" -eq 0 ]; then
    echo "COMPILE PASS ${#checks[@]}"
    exit 0
fi
echo "COMPILE FAIL $failed of ${#checks[@]}"
exit 1
