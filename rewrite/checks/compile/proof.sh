#!/usr/bin/env bash
# Shared by the five proof checks (proof-literal, proof-default, proof-kept, own-auth, raw-read).
#
# Usage: proof.sh NAME FEATURE CODE
#
# Builds ng-api with the feature FEATURE, which adds one mistake to ng-api's src/mistakes.rs: a
# way a handler could try to read a tenant without the server's credentials and a proof made
# for them inside ng-authz. It wants the compiler to refuse it with error CODE and with no other
# error code, every error in that file, then builds ng-api without the feature and wants no
# error.
set -uo pipefail
NAME=$1
FEATURE=$2
WANT=$3
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT" || exit 1

out=$(cargo check -q -p ng-api --features "$FEATURE" --message-format=json 2>/dev/null)
got=$(printf '%s\n' "$out" | python3 -I -c '
import json, sys
codes, where = set(), set()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except ValueError:
        continue
    msg = m.get("message") or {}
    if m.get("reason") != "compiler-message" or msg.get("level") != "error":
        continue
    code = (msg.get("code") or {}).get("code")
    if not code:
        continue
    codes.add(code)
    for sp in msg.get("spans", []):
        if sp.get("is_primary"):
            where.add(sp["file_name"].rsplit("/", 1)[-1])
print(" ".join(sorted(codes)) + "|" + " ".join(sorted(where)))
')
codes=${got%%|*}
files=${got#*|}
echo "$NAME: with $FEATURE, the compiler refuses with: ${codes:-nothing} (in ${files:-nothing})"
if [ "$codes" != "$WANT" ] || [ "$files" != "mistakes.rs" ]; then
    echo "$NAME: FAIL: want exactly $WANT, in mistakes.rs"
    exit 1
fi
if ! cargo check -q -p ng-api 2>/dev/null; then
    echo "$NAME: FAIL: ng-api does not compile without the mistake"
    exit 1
fi
echo "$NAME: without it, ng-api compiles"
