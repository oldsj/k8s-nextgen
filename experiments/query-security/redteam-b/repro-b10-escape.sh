#!/bin/bash
# B10 (new): output that JSON escapes six-fold ('<' becomes <). 1 MB of
# rows costs the worker ~28 MB and the supervisor ~12 MB per query; 4 actors
# x 4 slots take the supervisor (outside every cgroup) to ~200 MB.
. "$(dirname "$0")/lib2.sh"
for c in x '<'; do
E="WITH b AS MATERIALIZED (SELECT group_concat('$c$c$c$c$c$c$c$c$c$c', '') s FROM (SELECT 1 FROM instance LIMIT 7500)) SELECT i.name || b.s FROM b, instance i LIMIT 13"
echo "== character $c"; m -exec pool -attackers alice,a2,a3,a4 -k 4 -for 4s -attack "$E" -vsql "$VS"
done
