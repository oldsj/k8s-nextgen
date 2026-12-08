#!/bin/bash
# q2.sh : all checkpoint/restore cycles of Q2 (run in the node pod, under the bench lock)
cd /work
export R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
for i in 1 2 3; do echo "== warm $i"; ./ckpt.sh a 10.77.1.2 /work/img/q2-warm$i 1; done
echo "== idle"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle 0
echo "== idle background=false"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle-nobg 0 "" "--background=false"
echo "== warm compression=flate-best-speed, restore background=false"; ./ckpt.sh a 10.77.1.2 /work/img/q2-flate 1 "--compression=flate-best-speed" "--background=false"
echo "== warm restore background=false"; ./ckpt.sh a 10.77.1.2 /work/img/q2-nobg 1 "" "--background=false"
echo "== warm restore direct-io=on"; ./ckpt.sh a 10.77.1.2 /work/img/q2-dio 1 "" "--direct-io=on"
echo "== warm netstack"; R="/work/gv/runsc --root=/work/rs-ns --network=sandbox --platform=systrap" ./ckpt.sh b 10.77.2.2 /work/img/q2-ns 1
