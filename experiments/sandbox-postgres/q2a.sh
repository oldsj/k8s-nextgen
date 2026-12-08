#!/bin/bash
# q2a.sh : Q2 warm (x3) and idle checkpoint/restore cycles (node pod, under the bench lock)
cd /work
export R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
for i in 1 2 3; do echo "== warm $i"; ./ckpt.sh a 10.77.1.2 /work/img/q2-warm$i 1; done
echo "== idle"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle 0
echo "== idle background=false"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle-nobg 0 "" "--background=false"
