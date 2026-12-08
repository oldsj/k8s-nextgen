#!/bin/bash
# B15 (final retest): answering before reaping. A recycled or killed pool
# worker and its replacement share the slot's memory.max for a moment; with
# 4 tenants running the 109 MB query, a few replacements are killed by the
# kernel. Also: what recycling and cheap queries cost the supervisor.
. "$(dirname "$0")/lib3.sh"
H="WITH b AS MATERIALIZED (SELECT group_concat('xxxxxxxxxx', '') s FROM (SELECT 1 FROM instance LIMIT 7500)), c AS MATERIALIZED (SELECT i.name || b.s k FROM b, instance i LIMIT 600) SELECT k FROM c"
for r in 1 0; do echo "== pool, QS_RECYCLE=$r"; QS_RECYCLE=$r "$W/h3" multi -exec pool -attackers alice,u1,u2,u3 -k 4 -for 5s -attack "$H" | f; done
for e in pool proc; do echo "== $e, SELECT 1 flood"; "$W/h3" multi -exec $e -attackers alice,u1,u2,u3 -k 4 -for 4s -attack "SELECT 1" | f; done
