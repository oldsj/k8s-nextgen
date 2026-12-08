#!/bin/bash
# vfd.sh : after restoring the fork image onto copy f1, do the sandbox's open files belong to f1's copy or to the origin's directory? (by inode)
source /work/_v/vlib.sh
restore f1 /work/vb/f1 /work/vimg/c4 >/dev/null; waitup 10.77.25.2 10000; psql -h 10.77.25.2 -Atc 'select count(*) from pgbench_accounts' >/dev/null
find /work/vpg/c4 -printf '%i\n' | sort -u > /tmp/i.origin; find /work/vpg/c4-f1 -printf '%i\n' | sort -u > /tmp/i.f1
sp=$($R state f1 | jq -r .pid); for p in $sp $(pgrep -P $sp); do for fd in /proc/$p/fd/*; do stat -L -c '%i %d' $fd 2>/dev/null; done; done | awk '{print $1}' | sort -u > /tmp/i.open
echo "open inodes total=$(wc -l </tmp/i.open) in_f1_copy=$(comm -12 /tmp/i.open /tmp/i.f1 | wc -l) in_origin=$(comm -12 /tmp/i.open /tmp/i.origin | wc -l)"
stopc f1 KILL
