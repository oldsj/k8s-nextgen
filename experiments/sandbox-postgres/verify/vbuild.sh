#!/bin/bash
# vbuild.sh : restore with a different runsc build than the one that took the image (both directions)
source /work/_v/vlib.sh
NEW=/work/gv2/runsc
if [ ! -x $NEW ]; then mkdir -p /work/gv2 && cd /work/gv2 && U=https://storage.googleapis.com/gvisor/releases/release/20261207.0/x86_64 && curl -fsSLO $U/gvisor.tar.zstd -O $U/gvisor.tar.zstd.sha512 && sha512sum -c gvisor.tar.zstd.sha512 >/dev/null && tar --zstd -xf gvisor.tar.zstd; cd /work; fi
echo "old: $(/work/gv/runsc --version | head -1)  new: $($NEW --version | head -1)"
OLD="/work/gv/runsc --root=/work/vrs --network=host --platform=systrap"; NR="$NEW --root=/work/vrs --network=host --platform=systrap"
H=$(ip_of 29); RS=/work/gv/runsc setup g9 /work/vpg/g9 v9 29 1 >/dev/null
I=/work/vimg/g9; rm -rf $I; mkdir -p $I; $OLD checkpoint --image-path=$I g9; echo "checkpoint (old build) rc=$?"; $OLD delete -force g9
$NR create -bundle /work/vb/g9 g9 >/dev/null 2>&1; $NR restore -detach --image-path=$I -bundle /work/vb/g9 g9 > /work/logs/g9.r 2>&1; echo "restore with NEW build rc=$? $(tail -c 400 /work/logs/g9.r | tr '\n' ' ')"
sleep 1; echo "answers: $(psql -h $H -Atc 'select count(*) from w' 2>&1 | head -1)"; $NR delete -force g9 2>/dev/null; $OLD delete -force g9 2>/dev/null
# reverse: image by the new build, restored by the old one
$NR run -detach -bundle /work/vb/g9 g9 > /work/logs/g9.out 2>&1; waitup $H 30000
I2=/work/vimg/g9n; rm -rf $I2; mkdir -p $I2; $NR checkpoint --image-path=$I2 g9; echo "checkpoint (new build) rc=$?"; $NR delete -force g9
$OLD create -bundle /work/vb/g9 g9 >/dev/null 2>&1; $OLD restore -detach --image-path=$I2 -bundle /work/vb/g9 g9 > /work/logs/g9.r2 2>&1; echo "restore with OLD build rc=$? $(tail -c 400 /work/logs/g9.r2 | tr '\n' ' ')"
sleep 1; echo "answers: $(psql -h $H -Atc 'select count(*) from w' 2>&1 | head -1)"; $OLD delete -force g9 2>/dev/null; $NR delete -force g9 2>/dev/null
# control: new build restores its own image
$NR create -bundle /work/vb/g9 g9 >/dev/null 2>&1; $NR restore -detach --image-path=$I2 -bundle /work/vb/g9 g9 > /work/logs/g9.r3 2>&1; echo "control: new build restores its own image rc=$?"; sleep 1
echo "answers: $(psql -h $H -Atc 'select count(*) from w' 2>&1 | head -1)"; $NR kill g9 KILL; sleep 0.5; $NR delete -force g9
rm -rf $I $I2
