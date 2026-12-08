#!/bin/bash
# B5 retest: the kill's lateness under load. alice alone (x16, x32 gv), then
# 8 actors at their cap of 4 each (the CPU-fairness test: bob is the ninth).
. "$(dirname "$0")/lib2.sh"
m -exec pool -k 16 -for 4s -vsql "$VS"
m -exec pool -k 32 -amode gv -for 4s -vsql "$VS" -attack "SELECT count(*) FROM instance a JOIN instance b ON a.tenant = b.tenant"
m -exec pool -attackers alice,a2,a3,a4,a5,a6,a7,a8 -k 4 -for 6s -vsql "$VS"
