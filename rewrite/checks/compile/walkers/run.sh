#!/usr/bin/env bash
# A new type construct makes the compiler name every walker.
#
# The feature `mistake-new-construct` adds a construct to ng-kinds' `Type` and teaches no
# walker about it. The check builds ng-kinds with it and wants error E0004 (a match that does
# not cover every case) in each walker and nowhere else, then builds it without the feature
# and wants no error. A walker that matched on `Type` with a wildcard arm would compile with
# the construct and be missing from the list, so the check would fail naming it.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
WALKERS="assign carry_ids convert_filling describe display ref_paths refs same_type type_json"
cd "$ROOT" || exit 1

out=$(cargo check -q -p ng-kinds --features mistake-new-construct --message-format=json 2>/dev/null)
named=$(printf '%s\n' "$out" | python3 -I -c '
import json, re, sys
fns = set()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except ValueError:
        continue
    msg = m.get("message") or {}
    if m.get("reason") != "compiler-message" or (msg.get("code") or {}).get("code") != "E0004":
        continue
    for sp in msg.get("spans", []):
        if not sp.get("is_primary"):
            continue
        src = open(sp["file_name"]).read().split("\n")
        for i in range(sp["line_start"] - 1, -1, -1):
            f = re.match(r"\s*(?:pub(?:\([a-z]+\))? )?fn (\w+)", src[i])
            if f:
                fns.add(f.group(1))
                break
print(" ".join(sorted(fns)))
')
echo "walkers: with the new construct, E0004 names: ${named:-nothing}"
if [ "$named" != "$WALKERS" ]; then
    echo "walkers: FAIL: want exactly: $WALKERS"
    exit 1
fi
if ! cargo check -q -p ng-kinds 2>/dev/null; then
    echo "walkers: FAIL: ng-kinds does not compile without the mistake"
    exit 1
fi
echo "walkers: without it, ng-kinds compiles"
