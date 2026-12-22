#!/usr/bin/env bash
# A wildcard arm on `Type`, `Value`, `Op` or `Verdict` is refused.
#
# The feature `mistake-wildcard` adds one function per enum, each matching with a wildcard arm
# (ng-kinds' `mistake_wildcard` module). The check runs Clippy with it and wants the
# workspace's denied lint `wildcard_enum_match_arm` to fail each of the four and nothing else,
# then runs Clippy without the feature and wants it to pass.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
WANT="on_op on_type on_value on_verdict"
cd "$ROOT" || exit 1

out=$(cargo clippy -q -p ng-kinds --features mistake-wildcard --message-format=json 2>/dev/null)
named=$(printf '%s\n' "$out" | python3 -I -c '
import json, re, sys
fns = set()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except ValueError:
        continue
    msg = m.get("message") or {}
    code = (msg.get("code") or {}).get("code") or ""
    if m.get("reason") != "compiler-message" or msg.get("level") != "error" or not code.endswith("wildcard_enum_match_arm"):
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
echo "wildcard: with the mistake, wildcard_enum_match_arm refuses: ${named:-nothing}"
if [ "$named" != "$WANT" ]; then
    echo "wildcard: FAIL: want exactly: $WANT"
    exit 1
fi
if ! cargo clippy -q -p ng-kinds 2>/dev/null; then
    echo "wildcard: FAIL: Clippy refuses ng-kinds without the mistake"
    exit 1
fi
echo "wildcard: without it, Clippy passes ng-kinds"
