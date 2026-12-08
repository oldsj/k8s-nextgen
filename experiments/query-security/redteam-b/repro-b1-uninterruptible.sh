#!/bin/sh
# B1: one SQLite function call that sqlite3_interrupt cannot stop. instr(),
# replace() and trim() are quadratic and check no interrupt; the 200 ms
# deadline fires, but the call runs to the end. Several calls in one row add up
# (no interrupt check between a row's expressions). Expect exit 3 "time" after
# seconds, not ~200 ms.
. "$(dirname "$0")/lib.sh"
A="printf('%.*c', 500000, 'a')"; N="printf('%.*c', 250000, 'a') || 'b'"
echo "instr, one call:";   q alice v "SELECT instr($A, $N)"
echo "instr, three calls:"; q alice v "SELECT instr($A, $N), instr($A || 'a', $N), instr($A || 'aa', $N)"
echo "replace, one call:"; q alice v "SELECT length(replace($A, $N, ''))"
echo "trim, one call:";    q alice v "SELECT length(trim(printf('%.*c', 20000, 'a'), printf('%.*c', 20000, 'b') || 'a'))"
echo "same in gv (G refuses instr):"; q alice gv "SELECT instr(name, 'a') FROM workload"
