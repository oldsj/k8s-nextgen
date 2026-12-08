#!/bin/bash
# B3 retest: alice x32 ordinary scans against bob, through the fix round's
# supervisor (proc and pool). Before the fix (one process, shared heap) bob
# failed "out of memory" 50-77% of the time.
. "$(dirname "$0")/lib2.sh"
for e in proc pool; do echo "== $e"; m -exec $e -k 32 -for 4s -attack "SELECT count(*) FROM instance" -vsql "$VS"; done
