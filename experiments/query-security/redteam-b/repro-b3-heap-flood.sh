#!/bin/sh
# B3: the 64 MB heap limit is per process. 32 of alice's ordinary, in-budget
# scans at once (each ~45 ms alone; each connection keeps a 2 MB page cache)
# fill it, and bob's ordinary query fails with "out of memory" most of the
# time. The harness runs the builder's code in one process, as a control
# plane would: one connection per query, all tenants together.
. "$(dirname "$0")/lib.sh"
V="SELECT name, node FROM instance ORDER BY node, name LIMIT 20"
for n in 8 32; do echo "alice x$n:"; "$W/harness" pair -repeat 4s -n $n -vsql "$V" -attack "SELECT count(*) FROM instance"; done
