#!/bin/bash
# B4 retest: alice holds ~46 MB of SQLite heap (built with group_concat; the
# fix removed printf) while bob runs his group_concat. Also shows B9: in pool
# mode about every second run of the same query is killed by the kernel
# (memory.max), because the long-lived worker keeps the previous run's memory.
. "$(dirname "$0")/lib2.sh"
for e in proc pool; do echo "== $e"; m -exec $e -k 1 -for 4s -attack "$H" -vsql "$VG"; done
