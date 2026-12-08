#!/usr/bin/env bash
# In the pod: make /work/tpl/$REV/SIZE through the member (entries of 500, then a log snapshot).
set -euo pipefail
SIZE=$1; REV=${REV:?}
T=/work/tpl/$REV/$SIZE
rm -rf "$T"; mkdir -p "$(dirname "$T")"
start=$(date +%s)
/work/bin/$REV/sf seed -dir "$T" -size "$SIZE"
echo "seed $SIZE rev $REV: $(( $(date +%s) - start )) s, $(du -sh "$T" | cut -f1)"
ls -la "$T" "$T"/* | head -30
