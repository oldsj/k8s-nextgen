#!/bin/bash
# Item 4 prep: a pgbench scale-30 gold data disk and the .gold names the author's q1snap.sh / q2mig.sh expect.
source /work/lib.sh; cd $I
rm -f A-root.ext4 F-root.ext4 A-data.ext4 F-data.ext4 B-data.ext4
cp --sparse=always data.gold A-data.ext4; cp --reflink=always rootfs.ext4 A-root.ext4
t0=$(now); ch_start hA A 1G 2; wait_q $t0 90 >/dev/null; pgbench -i -q -s 30 -h 10.78.0.2 2>&1 | tail -1; psql -h 10.78.0.2 -qc checkpoint; pgstop; ch_stop A
mv A-data.ext4 pg30.gold; for n in A F; do ln -sf rootfs.ext4 $n-root.gold; ln -sf pg30.gold $n-data.gold; done
mkdir -p /work/out; du -sh /work; ls -ls $I
