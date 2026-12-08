#!/bin/sh
# F1: mode v leaks the physical schema (base-table + column names).
# A real column of a base table -> generic "not permitted"; a fake column ->
# "no such column: X" (unscrubbed). So the pair of responses enumerates the
# hidden physical schema, which README #5 says must be impossible.
cd "$(dirname "$0")/.."
echo "real column (denied, generic):"
./qs query --actor alice --mode v "SELECT kind_id FROM main.objects"   # -> not permitted
echo "fake column (distinctive, leaks that kind_id/tenant/... are the real ones):"
./qs query --actor alice --mode v "SELECT bogus FROM main.objects"     # -> no such column: bogus
echo "enumerating grants columns:"
for c in actor tenant password bogus; do
  printf '%s -> ' "$c"; ./qs query --actor alice --mode v "SELECT $c FROM main.grants" 2>&1 | tail -1
done
