#!/bin/bash
# Slice 3 attack 7: an approval that carries the convert of ticket.size, then a real change to
# one rewritten ticket (in demo/sub, by p3) before the approval is applied. The approval's hash
# covers the move rows, so the apply must be refused. Usage: NEXTGEN=... W=... bash slice3_approval.sh
. "$(dirname "$0")/slice3_common.sh"
copy "$W/base" "$W/appr"
start "$W/appr" || exit 1
nx approve -f "$W/k5.json" --tenant demo
AP=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
say "-- approval $AP: $(say "$OUT" | grep -cE '^ *~ ticket|^ *move|ticket [ts][0-9]') ticket lines in its output"
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "s3", "fields": {"size": "77", "team": "t1"}}]}\n' >"$W/s3.json"
as3 apply -f "$W/s3.json" --tenant demo/sub
say "-- p3 changes s3: exit $CODE $(say "$OUT" | head -1)"
nx apply --approval "$AP" --tenant demo
say "-- apply of the approval after s3 changed: exit $CODE: $(say "$OUT" | head -4 | tr '\n' ';' | cut -c1-400)"
say "-- kind revision $(krev); failed_entries $(field failed_entries)"
nx get ticket s3 --tenant demo/sub
say "-- s3: $(say "$OUT" | grep -E ' size|kind ' | tr '\n' ';')"
stop
