#!/bin/bash
# B6 retest: the watchdog race, in process, one connection reused. Queries
# sized to end near a 10 ms deadline, then a victim query at once; with and
# without background load. Counts victim failures.
. "$(dirname "$0")/lib2.sh"
for L in 0 6; do "$W/harness2" race -for 20s -deadline 10ms -load $L -attack 'SELECT count(*) FROM (SELECT 1 FROM instance a, instance b LIMIT 30000)'; done
