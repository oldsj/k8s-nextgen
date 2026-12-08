#!/bin/bash
# fork-reset.sh : (Lima VM, root) remove branches B and C and thin ids 1 and 2, keep A running
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
pkill -f 'pgbench -h' ; pkill -f 'psql -h'
for c in B C; do $R kill $c KILL 2>/dev/null; sleep 0.5; $R delete -force $c 2>/dev/null; done
for v in 1 2; do umount /vols/v$v 2>/dev/null; dmsetup remove v$v 2>/dev/null; dmsetup message /dev/mapper/pool 0 "delete $v"; done
$R list; dmsetup status pool
